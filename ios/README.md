# iOS 端（XcodeGen 工程，Windows 上编不了）

> Swift 源码与 PC 侧 / Android 侧协议同源；帧格式、16868、FTP 三处一致。
> **2026-12-14 复核**：配对与无线连接的多处硬伤已修（详见 `../docs/复核_20261214.md`）。
> 2026-12-20 已通过 GitHub Actions macOS runner 编译并产出未签名 IPA；Windows 本机仍未做真机安装和通信验证。

## 文件

| 文件 | 作用 |
|---|---|
| `project.yml` | XcodeGen 工程定义（iOS 15.0+，bundle id `com.xmcv.nbwireless`；`Sources/NinebotWireless` 排除 Info.plist/entitlements，另含 `Firmware/`(folder) 与 `assets/`） |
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
| `_tests/crypto_test.swift` + `crypto_vectors.json` | Encryption2 初始帧/会话帧 12 组向量（macOS runner 上 `swiftc` 编译执行） |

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
- 已做：GitHub Actions run `50602685951` 在 macOS runner 完成 `swiftc` 加密向量测试、`xcodegen generate`、`xcodebuild` Release 编译和 IPA 打包；Windows 本机未执行 Xcode。
- 未做：真机 BLE/WiFi/FTP/OTA/IAP 和主题上传；安装签名也未执行。**不能**把云端编译说成实机刷写验证。源码现已恢复受控主题上传入口，但仍按契约要求先体检、认证、确认，失败立即中止。

## v1.3（2026-12-14）：固件库 + 包体检

| 文件 | 作用 |
|---|---|
| `Sources/NinebotWireless/FirmwareLibrary.swift` | 内置固件/主题目录（源：github.com/ampm801031-ux/ninebot-tft-miui-firmware），运行时下载 + SHA-256 校验 + 缓存到 `Documents/FirmwareCache` |
| `Sources/NinebotWireless/PackageInspector.swift` | D2X5 头 / ZIP 中央目录 / `.md5` 配对 / NTM1 主题头解析（只读，不碰设备） |

- 烧写改成**两步确认**（① 准备看体检 → ② 确认才发 BEGIN）；
- 只有 `D2X5 + ZIP` 的 TFT OTA 包允许进 16868，其它格式直接拒绝；
- 主题 `.ntm` 先做 NTM1/大小/标识体检；通过连接和 Encryption2 认证后，按 `0x76→0x77（128 B）→0x78→0x8B` 受控上传，任一步失败立即停止。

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
| `Sources/NinebotWireless/BundledFirmware.swift` | 内置 8 件 MzMAX 资产清单 + SHA-256 校验 + Bundle 查找（`Firmware/MzMAX`，三档回退） |
| `Sources/NinebotWireless/Flasher.swift` | IAP（DIS `0x01` legacy 4B / TFT `0x23` size+MD5、128B、`responsePackCount` 分窗、`0x09` CRC、`0x0A RESET`）；主题包 `0x76/0x77/0x78/0x8B` |
| `Firmware/MzMAX/*.bin,*.ntm` | DIS 原厂/解速/候选、TFT v607 原厂/彩蛋、米系新版/2.5.15、EVA 主题（17 MB，`type: folder` 打进 App，Bundle 内路径 `Firmware/MzMAX/…`） |

- 烧写页新增「刷写方式」：WiFi 16868 / BLE IAP；IAP 也走两步确认，目标板由包类型决定（DIS→0x01、TFT→0x23）。
- 主题包上传的 `res_id/res_ver` 必须现场读，界面可手填；`0x78` 校验值为项目工具里的固定 4 字节（未验证）。

## 2026-12-20 整合修复（仅源码，仍无编译/真机）

| 项 | 修复 |
|---|---|
| IAP `0x09` CRC | `Flasher.verifyCrc()` 旧版把 `Σbytes` 按 `0xFFFF` 截断；改为完整 32 位累加取反，与 `nbfw.py iap_crc` / `OtaClient` 一致。长镜像（4 MB）旧版必算错 |
| 主题 `0x78` | 旧版无应答/被拒仍继续发 `0x8B` 并报成功；改为硬失败且不发 `0x8B`，成功文案明确标注"未真机实测" |
| BLE 临时配对 `0x5C` | `0x5C idx=0` 是"等按键确认"进度帧，旧版会被当成请求完成并误报"车辆拒绝 status=0"；`request()` 增加 `requireIdx`，配对请求只认 `idx=1` |
| 16868 重传 | `status=5` 未带已确认包号时旧版回落 `end` 会跳过整窗；改为从本窗开头重传 |
| 载入/白名单/状态机 | `applyBlob` 按 sha256 命中内置清单自动设置 `loadedKind/loadedBoard` 并复位 `otaArmed`；`armIap` 前置校验板号/白名单/认证；切换刷写方式复位待命；IAP 失败提示可用 `0x0A` 退出或断电，不报成功 |
| 工程配置 | `project.yml` 排除 Info.plist/entitlements 避免重复打包，补上 `assets/`（图标 PNG + Assets.car） |

### 内置资产的真实形态（重要）

- `mzmax_dis_*.bin`（412,736 B）与 `mzmax_tft_v607_*.bin` 是 **Ninebot TEA 外层加密的官方资产**（头 `0119b587…` / `a2b579c7…`），与 NinebotDebug/官方 App 用的 asset 同 sha256；只能走 **BLE IAP**（发送原始 asset，由设备侧处理）。
- `mzmax_tft_mios.bin` / `mzmax_tft_2515.bin` 是明文 `D2X5 + ZIP@0x80`，可走 **WiFi 16868**；`PackageInspector.isTftOta` 只对这类放行。
- 主题 `mzmax_theme_eva.ntm` 仅解析/展示；上传链路（0x76/0x77/0x78/0x8B）未真机验证。

### 本轮验证边界

- 已做（Windows，无 `swift/swiftc/xcodebuild/xcodegen`）：`python _tests/proto_replay.py`（8 用例，含新增 32 位 CRC 用例）、`Info.plist`/entitlements 解析、`project.yml` 引用路径与排除项检查、8 个内置资产大小/sha256 与 `BundledFirmware.swift` 清单逐一比对、Swift 括号/API 调用符号交叉检查。
- 未做：`xcodegen generate`、`xcodebuild`、`swiftc _tests/crypto_test.swift`、真机 BLE/热点/16868/FTP/IAP。**源码通过静态检查 ≠ 可编译/可刷写成功**。

## 2026-12-20 资源清单修复

- FirmwareLibrary.swift 已固定到上游提交 518a6785e287cf717c415a33e55f06a51ad643e9，不再跟随 main 漂移。
- 已更新 Mios/EVA 的大小与 SHA-256，并加入 BMW ID8、KTM Track Big 两个只读主题项。
- refreshBundled() 现在会实际计算内置文件 SHA-256；哈希不符时显示错误并禁止刷写。
- 主题上传按钮已禁用，iOS 只下载和解析 NTM1，不发送 0x76/0x77/0x78/0x8B。
- Actions run 50613163069 成功，产物为 发布_20261220/NinebotWireless-1.4-catalogfix-unsigned.ipa。
- 详细调查见 发布_20261220/iOS资源匹配修复与GitHub九号仪表资源调查.md。

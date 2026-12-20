# NinebotDebug for iOS

用 iPhone 或 iPad 连接九号仪表，查看车辆状态、管理 DIS 和 TFT 固件。支持 **iOS / iPadOS 16 及以上**，本项目由社区维护。

**[下载最新版 IPA](https://github.com/Boos4721/NinebotDebug-iOS/releases/latest/download/NinebotDebug-iOS-unsigned.ipa)**　·　[备用下载 · gh-proxy.com](https://gh-proxy.com/https://github.com/Boos4721/NinebotDebug-iOS/releases/latest/download/NinebotDebug-iOS-unsigned.ipa)　·　[更新说明](https://github.com/Boos4721/NinebotDebug-iOS/releases/latest)　·　[SHA-256 校验文件](https://github.com/Boos4721/NinebotDebug-iOS/releases/latest/download/NinebotDebug-iOS-unsigned.ipa.sha256)

> IPA 未签名，下载后需要自行签名安装。遇到「临时配对」闪退，请使用 **2.8.9 或更高版本**。更新 App 无需刷写车辆固件。

## 安装与更新

1. 在 iPhone 或 iPad 上点击 **下载最新版 IPA**，将 `NinebotDebug-iOS-unsigned.ipa` 保存到「文件」App。
2. 在已配置的 AltStore 或 SideStore 中选择该 IPA，用自己的 Apple 账户签名并安装。
3. 只想预览仪表时，直接进入[固件页的 QEMU 模拟器](#用-qemu-预览-tft)。要连接实车，请允许蓝牙访问，在「车辆」页连接仪表，等待读取身份完成后再选择配对方式。

已安装的用户可在「控制与设置 → 应用更新」检查版本。点「发布说明」可在 App 内查看版本号和更新内容，离线时也能查看随 App 提供的说明。需要旧版时，在[历史版本](https://github.com/Boos4721/NinebotDebug-iOS/releases?q=ios-v)中选择 `ios-v` 开头的标签，展开 **Assets** 下载 `.ipa`。`upstream-` 开头的条目是同步的上游资源。

从 2.9.2 起，「应用更新」会显示本机版本号和构建号，读取正式发布页的 `ios-update.json` 并按构建号比较。检查失败时会标明缓存或提示重试。2.9.1 及更早版本仍从固件清单检查更新。

**下载进度（2.9.3 起）**　在「应用更新 → 下载 IPA」中可查看进度、取消下载。SHA-256 校验通过后，点「保存 IPA 到文件」，再自行签名安装。「浏览器下载」仍提供 GitHub 和备用线路。下载固件时，页面底部会显示线路、已下载大小和百分比。若服务器未提供总大小，进度只显示已下载大小。

<details>
<summary>下载较慢、拿到旧包或想核对文件？</summary>

备用下载使用第三方代理，缓存可能延迟更新。遇到旧包时，从[最新发布页](https://github.com/Boos4721/NinebotDebug-iOS/releases/latest)的 **Assets** 直接下载该版本的 IPA 和 `.ipa.sha256`。在 macOS 上把两份文件放进同一目录，在该目录运行以下命令。

```sh
shasum -a 256 -c NinebotDebug-iOS-unsigned.ipa.sha256
```

看到 `NinebotDebug-iOS-unsigned.ipa: OK` 表示文件与发布的校验值一致。校验失败时请重新下载同一版本的两个文件。

</details>

## 常用功能

| 页面 | 可以做什么 |
| --- | --- |
| 车辆 | 扫描附近仪表、读取身份、临时配对或使用保存在钥匙串中的密钥认证。 |
| 固件 | 按车型下载 DIS / TFT 固件，导入或导出 BIN，进行 TEA / XTEA 转换。可用 QEMU 离线预览 TFT，支持蓝牙 IAP 和 TFT Wi-Fi OTA。 |
| 控制与设置 | 切换外观、查看日志、检查更新。MZMIX2024 还提供灯光、转把和功率相关功能。 |

**选择固件**　App 按需下载[固件目录](FirmwareAssets/)中的文件，校验大小和 SHA-256 后缓存在本机。清单可在「固件下载」里单独刷新。在「固件」页选择「TFT 2.5.15」后，可下载小米主题固件、原厂原版固件或原厂优化固件。

**管理缓存（2.9.2 起）**　在「固件 → 管理缓存」查看下载和导入的 BIN、总大小及校验值。点「加载」可离线恢复到对应的 TFT 或 DIS 栏。下载的固件需先选择匹配的车型，清单中已移除的固件仍可导出或删除。导入文件按仪表类型和内容去重，同名的不同版本会分别保留。2.9.1 及更早版本的下载缓存可以沿用，之前手动导入的文件需重新导入一次。

加载和导出前会重新校验 SHA-256。删除只影响缓存副本，原文件、已导出的备份及当前加载的内容会保留。iOS 可能自动清理缓存，请用「导出 BIN」把重要文件另存到「文件」App。

**写入前**　核对车型和仪表板卡，保留原始恢复包并确保供电稳定。`2PDA` 对应多个车型，需手动确认。「TFT 2.5.15」不会自动验证硬件兼容性。

**写入固件**　先在「车辆」页通过蓝牙认证。使用 TFT Wi-Fi 时，点「读取 TFT Wi-Fi」，到系统设置加入仪表热点，再回到 App 点「Wi-Fi 高速 OTA」，允许本地网络访问。如果蓝牙已断开，请重新认证并读取热点。使用蓝牙时直接选 TFT 或 DIS 对应的刷写按钮。

在「核对固件」页检查写入方式、车型、文件名和校验值，最后确认后才会发送数据。保持 App 在前台，在「固件」页底部查看进度和失败阶段。显示「已发送重启指令」后，仍需等待仪表完成升级并确认版本。

**反馈问题**　打开「控制与设置 → 诊断日志」，可筛选失败记录、复制或清空最近 150 条日志。复制内容包含软件及系统版本。请先检查隐私信息，再在 [Issue 表单](https://github.com/Boos4721/NinebotDebug-iOS/issues/new/choose) 中附上相关片段。无需为提交反馈重复刷写。

**功能边界**　当前没有经过验证的 TFT 闪存读取协议，「提取仪表固件」会提示暂不支持。TEA / XTEA 转换只处理已有文件。模拟器测试无法验证实际车辆的蓝牙连接、配对和固件写入。

### 读取 BFG 电池计量（2.9.2 起）

连接并认证后，打开「车辆 → BFG 电池计量 → 读取电池信息」。页面分别显示剩余电量、容量档位、档位标称容量和模块上报容量。BFG 标称电压和仪表电压配置都是配置值，两者不一致时会提示核对。仪表没有回应时仍会显示成功读取的 BFG 数据。

每次点击读取一次，断开连接后清除读数。这个功能只读，不会执行校准或修改电池参数。已用模拟回包验证，具体车型支持情况待实车确认。

## 用 QEMU 预览 TFT

**从 2.9.0 起**，IPA 内置 QEMU 模拟器。打开 **固件 → TFT 仪表 → QEMU 模拟启动**，选好来源后点「启动模拟」。无需配对或连接车辆。**从 2.9.1 起**，模拟器默认优先使用原生 QEMU JIT。系统未授予 JIT 权限时会自动切换到 TCI 解释执行，动态画面仍可能卡顿。

| 手头的文件 | 如何启动 |
| --- | --- |
| 原厂 TEA 加密包或 D2X5 明文包 | 在「TFT 仪表」导入完整 BIN，也可以选「TFT 2.5.15」下载小米主题、原厂版或优化版。模拟器自动在内存里处理加密包。 |
| 已解包的 `Out` 文件夹 | 直接进入模拟器，点「选择 Out 文件夹」。同一目录里要有 `nuttx_a7_psram_xip.bin` 和 `nuttx_a7.bin`，保留文件开头的 4 字节长度。无需重新打包。 |

也可以选工程根目录。模拟器依次查找 `out/`、所选目录、`build/release/out/` 和 `build/release/`。修改分件后点「重新启动」会重读这两份文件。选择目录不会改动刷写页加载的 BIN。要切回原来的包，点「停止 → 改用已加载的 BIN」。

目前验证的是 **BES2600 TFT 2.5.15**。默认跳过开机动画，通常需等待几十秒。打开「播放开机动画」可能需要几分钟。请只加载可信文件。

### 使用调试台

等主仪表出现，点 **一键演示** 即可观看桌面版的 47 秒流程。仪表从 A 档起步，依次展示转向灯、远光、音乐和来电，再切到 X2 档，达到 100 km/h 后制动回收。点 **归零** 可随时结束演示、清空排队的按键并回到驻车状态。

点左上角 **调试** 可直接选车速、切换转向灯、模拟来电或发送手把按键。点相机可分享 854 × 480 的仪表截图，点双箭头进入横向全屏。全屏时可用画面旁的上、下、确认和返回操作仪表，点滑杆图标打开同一套调试菜单。

在 **手把 → 离线升级演示** 选「新固件提示」，用确认键继续，或选「自动演示升级」观看完整流程。仪表会依次显示发现固件、升级中和即将重启，随后回到仪表。可随时退出。演示只改变模拟画面，不传输固件，也不会连接车辆。

| 面板 | 常用操作 |
| --- | --- |
| 手把 | 用上、下选择菜单，按确认进入。还可发送左、右、返回、长按返回、自定义和 Auto。连续按键会按顺序执行。 |
| 行驶 | 直接切换 0、60、61、100 km/h，或拖动车速和功率滑杆。打开「车速跟随」后会逐渐加减速并自动计算功率。展开「档位与功率配置」可启用皇冠、D、S 档或调整功率量程。 |
| 状态 | 切换灯光、TCS、READY、边撑和温度告警等状态。开启充电动画后，电量每两秒增加 1%，直至 100%。 |
| 数据 | 调整电量、续航、里程、胎压、胎温和气温。关闭「跟随本机时间」可固定仪表时钟。 |
| 手机 | 自定义联系人、号码、歌曲和歌手，预览来电与音乐界面。不会拨号或播放声音。 |

**外接键盘**　按 `⌘D` 开始或停止演示，按 `⌘.` 归零。在「手把」用方向键、回车和 Esc 操作菜单。在「行驶」用 `⌘0`、`⌘6`、`⌘7`、`⌘9` 切换快捷车速。在「状态」用 `⌘L`、`⌘R`、`⌘B` 切换左右转向和刹车。在「手机」用 `⌘I` 模拟来电，`⇧⌘M` 切换音乐。

**确认加速模式**　停止模拟后可以切换「优先使用 JIT」，默认开启。启动后看顶部标记，`JIT` 表示原生加速，`TCI` 表示解释执行。这个开关只选择执行方式，无法授予系统权限。若提示 JIT 不可用，可先用支持的调试或侧载工具为当前 App 进程开启 JIT，再点「重新启动」。没有 JIT 时建议关闭「播放开机动画」。

**怎么看卡顿**　顶部的 `fps` 统计最近两秒内每秒变化的画面数，静止时可以是 0。可在「行驶」里改变车速，观察仪表反应。「按键→下帧」记录最近一次按键到下一次画面变化的时间，动画也可能触发变化。长时间模拟会增加耗电和发热。

调试台只向本机模拟仪表发送数据，不连接或写入车辆。关闭页面或切到后台会停止模拟。模拟结果不能用来判断实车刷写兼容性。

## 构建与测试

在 macOS 安装 Xcode 和以下构建工具。首次编译会按[清单](TFTEmulator/sources.txt)下载并校验约 145 MiB 源码，再为目标架构构建 `NinebotTFTQEMU.framework`（TCI）和 `NinebotTFTJIT.framework`（JIT）。缓存位于 `build/tft-qemu/`，每个目标架构约需 1.3 GiB 空间。安装 IPA 的用户无需执行这些步骤。

```sh
brew install meson ninja cmake pkgconf python
```

用 Xcode 打开 [NinebotDebug.xcodeproj](NinebotDebug.xcodeproj)，或在仓库根目录执行以下命令。若未安装 iPhone 17 模拟器，请替换成已安装的设备名称。仪表测试会依次启动三种 TFT 2.5.15 样本和一个 `Out` 目录，检查菜单、快捷车速和完整演示，并将画面保存到 XCTest 附件。

```sh
xcodebuild -project NinebotDebug.xcodeproj -scheme NinebotDebug \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=latest' \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test
python3 -m unittest discover -s Tests -p 'test_*.py' -v
Scripts/package-unsigned-ipa.sh
Scripts/package-ios-source.sh
```

本地 IPA 位于 `dist/NinebotDebug-iOS-unsigned.ipa`，不包含仪表固件。源码打包脚本从当前 Git 提交和已校验的依赖缓存生成 `dist/NinebotDebug-iOS-source.tar.gz`。解压后可直接执行 `Scripts/package-unsigned-ipa.sh` 重建。源码包不含固件样本，运行完整测试请使用仓库检出版本。

推送分支会触发[构建和测试](.github/workflows/ios-build.yml)。发布时同步更新 `Info.plist` 与 [package_firmware.json](package_firmware.json) 的版本和说明，再推送 `ios-v` 加版本号的标签，由[发布流程](.github/workflows/ios-release.yml)生成 IPA、校验文件及对应源码包。

本项目用 SwiftUI 和 CoreBluetooth 移植自 [EVWD1337/NinebotDebug](https://github.com/EVWD1337/NinebotDebug)，车型与固件初始基线为 `d5161aa`。详见[许可证](LICENSE)和[第三方声明](THIRD_PARTY_NOTICES.md)。

[主线固件同步任务](.github/workflows/sync-upstream-firmware.yml)每六小时解析一次上游 `main`，在同一提交上核对 `app/src/main/assets` 下的 BIN。新文件或内容变更需先在 [Scripts/upstream-firmware.json](Scripts/upstream-firmware.json) 登记车型、大小、SHA-256 和加密状态。可用 `python3 Scripts/sync-upstream-firmware.py --dry-run` 预览变化。校验失败时保留现有固件和清单。[Release 同步任务](.github/workflows/sync-upstream-releases.yml)单独镜像上游发布。

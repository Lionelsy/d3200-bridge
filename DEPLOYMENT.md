# D3200 Bridge：源码构建、部署、30 分钟 soak 与回滚

适用：`soundcore Work` 虚拟麦克风（`D3200Mic.driver`）+ `D3200 Bridge` App（桥接带父
进程看门狗）。本文给出从源码到可部署安装包、部署机验收、soak 与卸载的完整路径；安装、
Gatekeeper 放行、首次配置、升级与迁移、卸载及常见问题见 [INSTALL.md](INSTALL.md)，通用
源码构建前提与步骤见 [docs/install-from-source.md](docs/install-from-source.md)，架构、
默认值与术语见 [docs/architecture.md](docs/architecture.md)，旧版升级与迁移细节见
[docs/migrate-from-preview.md](docs/migrate-from-preview.md)，公开文档索引见
[docs/README.md](docs/README.md)。

> English entry points: [README.en.md](README.en.md) · [INSTALL.en.md](INSTALL.en.md) ·
> [docs/install-from-source.en.md](docs/install-from-source.en.md) ·
> [docs/migrate-from-preview.en.md](docs/migrate-from-preview.en.md) ·
> [docs/architecture.en.md](docs/architecture.en.md). 本文仅提供中文。

> 本项目是第三方、非官方项目，与 Anker Innovations、soundcore 及字节跳动 / 飞书（Lark）没有隶属、赞助、授权或背书关系。
> 本文中的 `sudo`、安装器和 `killall coreaudiod` 都只由部署操作者手动执行；构建脚本
> 本身不安装、不提权、不写 HAL、不重载 coreaudiod。

---

## 0. 构建产物与版本锁步

App 以 8 项基础参数启动桥接 helper：`--tcp 127.0.0.1:17890 --profile <模式> --profile-file <路径>
--parent-pid <pid>`（`soundcore-manager/lib/platform/bridge_service.dart` 的
`buildBridgeHelperArgs`）。配置键 `monitorSleepWhenIdle` 默认开启（设置 → 诊断
「空闲时暂停回读监听」，下一次 helper 启动生效），为 true 时在末尾追加第 9 项无值参数
`--monitor-idle-sleep`，只有从可读设置文件读到显式 false 时才回到 8 项（关闭休眠、回读监听常开）；该配置键只在每次真正启动 helper 前读取一次。
设置文件损坏、不可读或不是普通文件时仍按默认值 true 处理（追加该参数，原文件不改写）；
只有设置加载器本身抛异常时才回退为常开（不追加该参数）。旧 helper 不认识这个无值选项，会以
`[Bridge] unknown option: --monitor-idle-sleep` / `exit 1` 退出并进入下面的退避重试；
所以安装新 App 时必须通过 `packaging/build-installer.sh --build-app` 重编并重嵌 helper。另：更早的 helper 不认识 `--parent-pid` 时，会把它当成
设备名（位置参数分支），随后报 `device not found: <pid>` 并 `exit(1)`（`bridge/main.swift`
的参数解析与设备 guard；当前 helper 对未知 `--` 选项在 `findAudioDevice` 前直接
`unknown option` 退出）。

App 见到 helper 退出后按 1→2→4→8→16→32 s 退避无限重试
（`bridge_service.dart` 的 `_onExit` / `_scheduleRetry`，退避上限 5 次移位）。失败计数只在
helper 稳定运行 ≥10 s 后才归零（`_stableRun` + `_helperUptime`），所以「启动后立刻 exit 1」
会真正退避，不会退化成每秒 fork 一次的循环。表现是「完全没有麦克风」，日志里反复出现
`helper exited (code 1) after 0s` 和 `device not found: <pid>` 这类行，间隔逐步拉长到 32 s。

因此：

1. **任何本地 `flutter build macos` 之后都必须重编并重嵌 helper**。`flutter build` 不会更新
   `Contents/Resources/pcm2blackhole`，它保留的是上一次嵌入的二进制。Release 与部署路径是
   `packaging/build-installer.sh`（“Building arm64 bridge”用
   `swiftc -O -swift-version 5 -target arm64-apple-macos14.0` 编译 arm64-only 的桥接，
   随后复制进 App 并 `codesign --force`；顺序不能反）；`--build-app` 只是让它
   先跑 `flutter build macos --release`。Debug 构建后可用 `packaging/embed-debug-helper.sh`
   重编、嵌入并重签 Debug 产物（`--check` 只校验不改 App；脚本拒绝修改 `dist/`、Release
   产物与 `/Applications` 下的 App），它只改宿主架构的 Debug helper，不能替代 Release 验收。
2. **不要用裸 Debug/Release 构建产物做发布验收**：它们内嵌的 helper 可能仍是旧版。
   验收一律用 `build-installer.sh` 打出来的包（Debug 调试可先用
   `packaging/embed-debug-helper.sh` 重嵌），除非按同一顺序手动重嵌并重签。
3. 想确认某个 App 里的 helper 是否已更新：

   ```bash
   strings -a "/Applications/D3200 Bridge.app/Contents/Resources/pcm2blackhole" \
     | grep -Fc -- '--parent-pid'      # 期望 >= 1（旧二进制为 0）
   ```

   Debug 构建产物可直接运行 `./packaging/embed-debug-helper.sh --check`（默认路径或
   `--app <bundle>`）确认内嵌 helper 是否与当前桥接源码一致。

`packaging/build-driver.sh` 与 `packaging/build-installer.sh` 的版本默认从
`soundcore-manager/pubspec.yaml` 的 `version` 解析（当前源码 `1.4.0+15`，构建脚本得到短版本
`1.4.0` 与构建号 `15`，注入驱动 `Info.plist` 与 pkg 组件）；格式非法或缺 `+BUILD` 后缀时
直接失败，不会编造版本号。`VERSION`（仅短版本）与 `BUILD_NUMBER`（纯数字）可显式覆盖。
pkg receipt、安装包与 App 版本必须一致，否则 `installer`/`pkgutil` 无法区分构建。

helper 日志里引擎重启的结果行保留原前缀并追加 `elapsed=<n>ms`（
`[Bridge] engine restart succeeded (elapsed=<n>ms)` 与
`[Bridge] engine restart failed (stage=… domain=… code=…) elapsed=<n>ms`），soak 对
`engine restart` 的 FAIL 子串匹配不变。App 侧回读监听空闲休眠默认开启（配置键
`monitorSleepWhenIdle`，下一次 helper 启动生效）：`monitor sleeping` 与
`monitor listening on` 是回读轴进入空闲 / 恢复的证据行，`monitor wake …`、
`monitor pre-roll …` 与 `monitor idle self-check …` 属于诊断行，不影响 App 健康判定。
详见 [bridge/README.md](bridge/README.md) 的「回读监听空闲休眠（可选）」与
[docs/architecture.md 的「回读监听与空闲休眠」](docs/architecture.md#回读监听与空闲休眠)、
[docs/architecture.md 的「配置键与默认值」](docs/architecture.md#配置键与默认值)。

---

## 1. 从源码构建（开发机）

通用前提、构建步骤与产物清单以 [docs/install-from-source.md](docs/install-from-source.md)
为准；本节保留部署路径特有的版本锁步、helper 重嵌与验收说明。前提：

- 构建机为 Apple Silicon（arm64）的 **macOS 26.2 及以上**（Xcode 26.4 的宿主要求，以 Apple 对所用
  Xcode 的要求为准；与
  [docs/install-from-source.md 的「前提」](docs/install-from-source.md#前提) 一致），并安装
  **Xcode ≥ 26.4（Swift ≥ 6.3）**；App、驱动、桥接与 `pcm2text` helper 的**部署目标**都是
  macOS 14.0，从当前 `main` 构建的产物仅支持 macOS 14 及以上的 Apple Silicon（arm64），不支持 Intel 与 macOS 12/13（`v1.4.0` Release 同样为 arm64-only、macOS 14.0+；legacy `v1.3.0` Release 按其冻结 tag 为 universal、macOS 12.0+）；
- 完整 Xcode + Command Line Tools；
- Flutter stable **3.50.0**（`pubspec.lock` 下界为 Dart ≥3.13 / Flutter ≥3.47；
  Flutter 3.47–3.49 未在本项目验证）；
- CocoaPods（`flutter build macos` 会触发 `pod install`）；
- 本地转写 helper 构建工具：`engine/build-helper.sh` 需要 `swift`（≥ 6.3）、`git`、`curl`、
  `shasum`、`unzip`、`lipo`、`vtool`、`otool`、`nm`、`codesign`、`install_name_tool`、
  `strings`、`strip`、`xcrun`；首次构建需联网检出固定提交的 `mlx-swift` 0.33.1 /
  `mlx-audio-swift` v0.2.2、用 `curl --noproxy '*'` 下载并校验官方预编译
  `Cmlx.xcframework`（SHA-256 固定）到 `engine/.build/` 本地缓存，并按 `Package.resolved`
  获取固定的 SwiftPM 依赖；不调用 Metal 工具链、不需要 CMake 或 Python 3；`engine/tests/run.sh`
  只需要 `swiftc`（离线 Swift 测试，不下载模型权重）；
- 可选：ffmpeg（soak 需要 `-readrate` 与 `-readrate_initial_burst` 支持）。

### 1.1 驱动

```bash
./packaging/build-driver.sh
```

脚本从 `blackhole-src/` 的源码用 `xcodebuild` 构建 arm64-only、macOS 14.0 的 bundle，
修正 `Info.plist`（`CFBundleName=D3200 Mic`，`CFBundleExecutable` 取
`packaging/product.env` 的 `DRIVER_EXECUTABLE`，当前为 `D3200Mic`；短版本与构建号由
`pubspec.yaml` 注入），`pkgbuild` 使用显式 component plist 声明
`BundleIsRelocatable=false`，清理成对 AppleDouble 条目后 ad-hoc 签名，输出
`dist/r4/D3200Mic.driver` 与 `dist/r4/D3200Mic-Driver.pkg`。构建固定 `umask 022` 并保证
payload 可读；驱动由 `xcodebuild` 以 `ARCHS="arm64"`、
`MACOSX_DEPLOYMENT_TARGET=14.0` 构建，上游输入指纹未变时复用缓存的驱动 bundle 与 pkg
（任何不一致回退全量构建）。桥接的 arm64-only `swiftc` 编译在 `build-installer.sh` 的
`build_bridge` 中完成。它不安装任何东西。

> `D3200 Mic` 是驱动 bundle 的内部 `CFBundleName`，与 bundle 文件名 `D3200Mic.driver`、
> 可执行文件 `D3200Mic` 不是同一字符串；它**不是**设备显示名，也不能用来判断旧驱动
> （旧驱动只看 bundle 文件名与 `CFBundleIdentifier`）。系统「声音 → 输入」与 Typeless
> 里看到的设备名由 `blackhole-src` 的 `kDriver_Name` 决定，当前为 `soundcore Work`。

### 1.2 App 与一键安装包

```bash
./packaging/build-installer.sh --build-app
```

产物在 `dist/`：`D3200Bridge-Installer.pkg`（驱动 + App）、`D3200Mic-Driver.pkg`（只含
驱动）、`D3200 Bridge.app`、`INSTALL-NOTES.txt`、`uninstall.sh`、`build-manifest.txt`（部署
指纹，仅当自检与 `verify-r4.sh --require-deployable` 都通过时保留）与 `SHA256SUMS`。文件名与
bundle id 由 `packaging/product.env` 定义；修改该文件后必须重新构建，不要手工重命名产物。
`--build-app` 是实际部署的必需项，不是加速开关：不带它时脚本复用已有的 Release App，
并先验证该 App 的 App.framework 含 `helper args parent-pid`；不含就失败并提示
`--build-app`。这是为了防止「新 helper + 旧 App」混装。`build-installer.sh` 每次都会先运行
`packaging/build-engine.sh`（调用 `engine/build-helper.sh`：固定提交的 `mlx-swift` 0.33.1 /
`mlx-audio-swift` v0.2.2 检出 + 两处 `engine/patches/` 补丁 + 官方预编译
`Cmlx.xcframework`，不调用 Metal 工具链、不需要 CMake）避免复用旧 `pcm2text`，产出
`dist/r4/pcm2text`（arm64、minos 14.0）与 `dist/r4/pcm2text-libs/{Cmlx.framework,
libswiftCompatibilitySpan.dylib}`，并把 helper 嵌入 `Contents/Resources/pcm2text`、把两个
sidecar 嵌入 `Contents/Resources/pcm2text-libs/`，按闭合集合校验（仅这两个 sidecar）。
构建清单写入 `pcm2text_sha256`、`pcm2text_source=mlx-swift` 与
`pcm2text_mlx=mlx-swift 0.33.1 / mlx-audio-swift v0.2.2`；安装包 Distribution 声明
`hostArchitectures="arm64"` 与 `<os-version min="14.0"/>`，`verify-r4.sh` 会断言展开后的
Distribution 与产物均为 arm64-only、minos 14.0。

重签 App 必须显式使用 `soundcore-manager/macos/Runner/Release.entitlements`，**不能**用
`--preserve-metadata=entitlements`。签名后脚本会断言 App entitlements 不含
`com.apple.security.get-task-allow`，嵌入的 helper 含 `--parent-pid` 且 Arm64-only 架构
与 `minos 14.0` 均符合要求（`FlutterMacOS.framework` 是 Flutter 上游提供的预编译框架，
只要求含 arm64 slice）。任何一条不满足都算打包失败。

签名现状：App 与驱动是 ad-hoc 签名；安装包未签名、未公证（`pkgutil --check-signature`
应为 `Status: no signature`，`codesign -dv` 的 App 应为 `Signature=adhoc`）。首次打开可能
被 Gatekeeper 拦截：右键 pkg/App → 打开；较新 macOS 若右键没有「打开」，到
**系统设置 → 隐私与安全性** 点「仍要打开」。
仓库不配置、不要求 Apple Developer ID、开发者证书或公证步骤，也不能把产物描述为
“已签名”或“已公证”；不要关闭 SIP 或 Gatekeeper。GitHub Release 资产由 GitHub Actions
从冻结 tag/SHA 构建，先上传 Draft 再由维护者人工发布，签名现状与放行方式相同。

### 1.3 独立桥接（调试）

```bash
cd bridge
swiftc -swift-version 5 -target arm64-apple-macos14.0 -o pcm2blackhole main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift \
  -framework AVFoundation -framework CoreAudio
./pcm2blackhole --tcp 127.0.0.1:17890    # 或从 stdin 读 PCM
```

独立桥接只用于调试。`--tcp` 是 TCP 客户端：17890 的监听方是 App 的 PcmTap；App 启动时
也会拉起内置 helper 并写同一个设备，所以不要再启动第二个 helper。没有独立的 17890
数据源时用 stdin 模式（见 `bridge/README.md`）。正常运行由 App 启动内置 helper；两者
不能同时写同一个 `soundcore Work`。

### 1.4 构建时的许可材料

驱动来自 GPL-3.0-only 的 BlackHole 修改版（见 [blackhole-src/LICENSE](blackhole-src/LICENSE)
与 [blackhole-src/NOTICE](blackhole-src/NOTICE)），App 使用第三方依赖：
当前依赖树中的全部软件依赖均采用 OSI 认可的开源许可，不含自定义许可、非商业许可或来源许可限制的组件。
该句只陈述当前软件依赖树（`soundcore-manager/pubspec.lock`、`engine/Package.resolved`、
`LICENSES/pub-dependencies.tsv` 与 `LICENSES/native-dependencies.tsv`）；BLE 由 App 内原生
Swift 层直接使用系统框架 CoreBluetooth，不引入第三方 BLE 组件；本地转写 helper 是单一
Swift MLX 实现，其第三方 SwiftPM 依赖（`mlx-swift`、`mlx-audio-swift`、`swift-transformers`、
`swift-huggingface`、`swift-jinja`、`swift-crypto`、`swift-asn1`、`swift-collections`、
`swift-numerics`、`EventSource`、`yyjson`、`zstd`）为 MIT / Apache-2.0 / BSD-3-Clause，
官方预编译 `Cmlx.xcframework` 包含 MIT / Apache-2.0 组件，随包的
`libswiftCompatibilitySpan.dylib` 来自 Swift 工具链；`swift-crypto` 内 vendored 的 XKCP
（CC0 / 公有领域，不是 OSI 认可许可）未被链接，构建会校验 helper 与 sidecar 符号表中不含
XKCP / Keccak / Kangaroo / FIPS202 符号；可选下载的 3 档 `mlx-community` 模型目录
（Apache-2.0 / MIT）不进入仓库、不随仓库捆绑，也不计入依赖树；Material Icons（CC BY 4.0
字体素材）、图片与品牌素材以及 `blackhole-src/` 中保留的上游文档与素材不在该句范围内。
通过 GitHub Release 分发二进制时（发布流程见 [docs/RELEASING.md](docs/RELEASING.md)），
必须在同一 Release 随附根 [LICENSE](LICENSE)、[NOTICE](NOTICE)、
[THIRD-PARTY.md](THIRD-PARTY.md)、`LICENSES.tar.gz`，并按 GPLv3 §6 提供固定 tag 的
对应源码归档或书面 offer；如果发布者自行对外分发二进制，同样必须履行这些义务。
`build-installer.sh` 会把根目录的许可材料复制到 App 的
`Contents/Resources` 与 `dist/`；缺少 `LICENSE`/`NOTICE`/`THIRD-PARTY.md`/`LICENSES/`
时 `stage_license_payload` 直接 `exit 1`（fail-closed），不会生成静默缺 notices 的安装包。
独立 `D3200Mic-Driver.pkg` 只带驱动 bundle 内的 GPL `LICENSE`，不含根 notices；分发这个
包时同样要按 GPLv3 §6 随包提供对应源码或书面 offer。以下为事实与工程约束，非法律意见，
正式发布前建议咨询律师。

---

## 2. 实际部署（由操作者手动执行）

1. **退出菜单栏 App**。安装会删除旧驱动并重载 CoreAudio；运行中的桥接会陷入
   `device not found` 重启循环。

2. **安装**：

   ```bash
   sudo installer -pkg "dist/D3200Bridge-Installer.pkg" -target /
   ```

   也可以双击 pkg 并输入管理员密码。安装包会放置 `D3200Mic.driver`，并按 bundle 文件名
   与 bundle ID 删除历史遗留的 `soundcoreWork.driver` 与 `AnkerMic.driver`（不动
   `BlackHole2ch.driver`），重载 CoreAudio，并把 App 装到 `/Applications`。文件名像旧
   驱动但 bundle ID 不匹配的 bundle 不会被当成历史遗留删除。

3. **确认设备出现**：**系统设置 → 声音 → 输入** 里应有 **`soundcore Work`**。没有就按顺序试：
   `sudo killall coreaudiod`、重装 `dist/D3200Mic-Driver.pkg`（`build-installer.sh` 会把它
   复制到 `dist/`；只跑 `build-driver.sh` 时在 `dist/r4/`）、注销并重新登录。不要建聚合设备——
   那会让环回静音。从当前 `main` 构建的安装包只支持 macOS 14 及以上的 Apple Silicon（arm64）（`v1.4.0` Release 同样如此；legacy `v1.3.0` Release 按其冻结 tag 为 universal、macOS 12.0+）。

4. **启动 App 并授权**：蓝牙 + 麦克风。Typeless 的麦克风必须选
   `Auto-detect (soundcore Work)` 或 `soundcore Work`。

5. **确认新 helper 生效**：App 日志
   `~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Library/Logs/soundcore-bridge.log`
   里应出现 `[Bridge] helper args parent-pid=<pid>`（只在真实 helper 分支打印），随后是
   `[Bridge] connected to 127.0.0.1:17890` 和 `pcm2blackhole ready: soundcore Work ...`。
   没有 `parent-pid` 行 = 跑的还是旧 App。这一行只证明 App 侧参数拼装是新的；helper 自身
   的权威判定仍是第 0 节的 `strings -a <helper> | grep -Fc -- '--parent-pid'`。
   旧 helper 会把 pid 当设备名并 `exit(1)`，所以看不到 `connected` / `ready` 也说明版本
   不匹配。

### 2.1 驱动 UID 变化与重选

驱动的设备 UID 由 `kDriver_Name` 派生；当前驱动名是 `soundcore Work`，所以新 UID 是
`soundcore Work_UID`。部署与回滚时必须按代确认（完整迁移判定与步骤见
[docs/migrate-from-preview.md](docs/migrate-from-preview.md)）：

| 从哪一代升级 | bundle 文件 / ID | UID 变化 | 部署后必须做什么 |
|---|---|---|---|
| 最早 `soundcoreWork.driver` | `com.soundcore.work.driver` | 不变（仍是 `soundcore Work_UID`） | 打开声音设置确认默认输入没有回落；Typeless 仍需确认选中 `soundcore Work`。App 的首页（桥接端到端就绪时）与菜单栏 popover 会检测并引导；设置页「音频链路」显示三行状态并提供「设为默认输入」按钮 |
| 第二代 `AnkerMic.driver` | `com.anker.ankermic.driver` | 旧 UID → `soundcore Work_UID` | **必须重选**系统输入、系统输出（如果曾选它）与 Typeless 麦克风；旧选择会失效 |
| 全新安装 | — | 首次出现 `soundcore Work_UID` | 选择系统输入与 Typeless 麦克风 |

- 回滚同理：回到 `AnkerMic.driver` 会改变 UID，必须重选；回到
  `soundcoreWork.driver` 时 UID 不变，但也要确认默认输入。只回滚 App 或只回滚驱动都会
  造成版本不匹配。
- App 会检测系统默认输入：首页（桥接端到端就绪且已连接/录音时显示横幅）与菜单栏 popover
  在默认输入不是 `soundcore Work`（虚拟麦克风）时提示并引导；「设为默认输入」只尝试一次，
  失败会打开系统设置 → 声音 → 输入。这是检测 + 引导，不当成「一键切换一定成功」。设置页
  「音频链路」显示「蓝牙设备 / 驱动 / 系统输入」三行状态并提供「设为默认输入」按钮
  （失败时给出提示与手动路径）。
- 配置键 `autoRestoreDefaultInput`（默认关闭；设置 → 音频链路「防止蓝牙耳机抢走麦克风」
  可开关）启用后只在「前一个稳定默认输入是 `soundcore Work` 且近期有设备列表变化/新的
  默认设备」时尝试自动切回；手动切换输入时通常不会自动切回，实际表现取决于系统如何触发切换；10 s 内第 4 次切回会暂停 60 s
  并发应用内提醒（标题「默认输入守护已暂停」，正文说明自动切回已暂停 60 秒并提示可在设置中
  关闭「自动切回默认输入」）。该守卫的真实耳机切换行为仍需部署机验收，不能因离线测试
  通过就标为已验证。
- 不要用显示名判断当前装的是哪一代驱动：最早一代与当前代的显示名都是
  `soundcore Work`。只按 `D3200Mic.driver` / `soundcoreWork.driver` / `AnkerMic.driver`
  这些 bundle 文件名和对应的 bundle ID 判断。
- 新旧驱动不要同时留在 HAL 目录；安装器会清理旧 bundle，卸载脚本也能按文件名 + ID
  清理。发现两个同名音频设备时，先查 bundle，而不是猜显示名。

---

## 3. 30 分钟稳定性 soak（部署机手动运行）

前提：

- 已装 `soundcore Work`：`system_profiler SPAudioDataType` 的输出里必须有这个名字。
  `--check` 先捕获 profiler 输出、再在 shell 里匹配（不走 `grep -q` 管道，避免 pipefail
  下的 SIGPIPE），没有就 `REFUSED` 并 exit 1。
- **ffmpeg 具备漂移窗口需要的选项**：脚本从 `ffmpeg -h full` 的输出里检查
  `-readrate_initial_burst` 和 `-readrate`，再用 0.05 s 的 lavfi 正弦做一次能力冒烟；
  缺任何一个都 `REFUSED` 并 exit 1。老版本 ffmpeg 会静默忽略速率参数，那样漂移窗口就
  不是 600 ppm，判定会失去意义。
- **已退出菜单栏 App**。App 的 helper 也在写同一个 `soundcore Work`，两个 writer 混流后
  队列/readback 数字不再描述这次 soak。脚本检测到已有 `pcm2blackhole` 进程时直接
  exit 1，只有显式 `--force` 才继续；`--force` 的运行永远不算验收。
- **终端要有麦克风权限**（系统设置 → 隐私与安全性 → 麦克风）。桥接的 readback watchdog
  用第二路输入流读回声卡；没有权限时 monitor 起不来或读回静音，helper 会打印
  `monitor start failed` / `monitor stopped -> restart`，脚本按硬 FAIL 处理。不要为了让
  soak 变绿去关 watchdog。`--check` 无法探测 TCC 权限，只打印提醒，所以
  `preconditions passed` 不代表 readback 一定能读到声音。

```bash
cd bridge
./soak-30m.sh --check            # 只跑前置检查，不播音、不取锁
./soak-30m.sh                    # 默认设备 "soundcore Work"，30 分钟验收
./soak-30m.sh --duration 180     # 3 分钟 smoke，不是 30 分钟验收
./soak-30m.sh --verify-log DIR   # 离线回放已有 run.log/qcounts，不播音
# 部署机没有 swiftc 时，直接测随包发布的 helper：
./soak-30m.sh --helper "/Applications/D3200 Bridge.app/Contents/Resources/pcm2blackhole"
```

`--check` 校验 ffmpeg 能力、helper 可执行、helper 新鲜度、`soundcore Work` 设备存在、helper
参数面、并发 helper，打印 `CHECK OK: helper=... device="soundcore Work"`、漂移窗口、60 s ready
预算和本次日志路径后退出。它只额外跑 `ffmpeg -h full` 和 0.05 s 的 lavfi 能力冒烟，
不播放长音频、不打开音频设备、不取锁。参数面探针是
`"$HELPER" --parent-pid 0 </dev/null`，必须打印 `bad --parent-pid value`：
`bridge/main.swift` 的 `--parent-pid` 解析分支在 `findAudioDevice(named:)` 之前就退出，
所以探针不会占用 `soundcore Work`；老 helper 把未知选项当位置参数（最后一个位置参数成为
设备名），会「能跑但静默丢掉 profile/parent-pid」，因此被拒绝。非默认设备名同样被拒绝：
脚本会把 1800 s 的 440 Hz 打到那个输出设备上，换设备只能在 bench 排障时配合 `--force`，
不能拿这种运行做 soak 验收。

脚本做什么：`ffmpeg -re` 实时产生 1800 s、440 Hz、48 kHz、单声道、PCM16
（172800000 B，96000 B/s），经 FIFO 喂给 helper。默认运行拆成三段：

- `0 .. DURATION*2/5`（1800 s → 720 s）：`-readrate 1`；
- 接下来 300 s：`-readrate 1.0006`（600 ppm），逼 `DriftResampler` 偏离 step 1.0；
  队列稳态约 160 ms（控制律 `step = 1 + (queueMs-120)*1.5e-5`；1.002 的稳态约 253 ms，
  会超过 200 ms 上限，所以用 1.0006）；
- 剩余时间：`-readrate 1`。

三段都在后台启动、各自 `wait` 收退出码；中间段失败不会被最后一段的 0 掩盖，143 只在本
脚本 abort/cleanup 主动 TERM 时归一化。`DURATION < 900` 或窗口放不下时跳过漂移段并在
输出里注明（短跑不是验收）。

helper 按发布路径启动：

- `--profile shirt`，外加 `--profile-file <临时 JSON>`。运行中的 watcher 每 5 s 采样，
  在 `DURATION/3`（默认 1800 s 时 600 s）写入 `{"profile":"far"}`、再过 60 s（660 s）写回
  `"shirt"`，每次都以同目录临时文件 + `mv -f` 原子替换，验证桥接的目录事件热切换（约 50 ms
  合并，≤15 s 兜底轮询；日志 `[Bridge] audio profile=far (live)` / `... shirt (live)`）。
- `--parent-pid $$`：与 App 启动 helper 的参数形状一致。脚本本身是父进程，不会中途死掉；
  父死即退的语义在第 4 节单独验证。
- 仍然**不带** `--tcp`（会与 App 抢 17890）。

日志与锁：ffmpeg 的 stderr 被丢弃；helper 的 stderr 同时留在终端并 `tee -a` 到每次运行
唯一的日志：

```text
bridge/soak-30m-<UTC>-<DURATION>s[-force].log
```

运行开始先写 run header（run id、helper、device、duration、force、drift 参数），所有
`RESULT:` 行也追加进这个文件；旧运行的日志不会被截断。`bridge/soak-30m.log` 只是指向
最近一次运行的符号链接，**权威证据是唯一文件名的那份**。

非 `--check`/`--verify-log` 的运行在 `${TMPDIR:-/tmp}/pcm2blackhole-soak.lock` 取目录锁
（目录里写 pid），并发运行直接 `REFUSED`。锁内 pid 存活就拒绝；pid 缺失/不可解析时，
锁目录 mtime < 60 s 视为「另一个 run 正在启动」，否则按 stale 清理；死 pid 直接清理。
退出时只释放自己的锁。

运行期间每 5 s 用 `ps -axo pid=,comm=` 扫一次，按可执行文件 basename 匹配
`pcm2blackhole*`（`pgrep -x` 只认精确名字，看不到改名/拷贝的 helper）：出现不属于本次
运行的第二个 helper 就写 abort 标记、TERM 掉本次 helper（以及本 shell 的 ffmpeg 子进程）
并中止。watcher 本身死亡、或心跳/队列采样没跑到最后，同样判 FAIL。

helper 来源与新鲜度：默认 `./pcm2blackhole`（bridge 目录内）。脚本会比较它与
`main.swift` / `BridgePolicy.swift` / `BridgeSelfTest.swift` / `AudioProcessor.swift` /
`DriftResampler.swift` 的 mtime，源码更新而二进制
过期时拒绝运行并打印重编命令。用 `--helper` 指向 App 内的打包产物时不做 mtime 检查——
那是 `packaging/build-installer.sh` 用 `swiftc -O -target arm64-apple-macos14.0` 为
arm64、macOS 14 编出的二进制再嵌入的，与仓库里手工编译的 `./pcm2blackhole` 不是同一个文件。

判定（自动执行，最后一行 `RESULT:` 是唯一结论）：

- 硬 FAIL：
  - 日志出现 `no-hear`（readback watchdog 判定输出无声）；
  - 日志出现 `drop stale backlog`；
  - 日志出现 `restart engine`，以及其它引擎/监控重启串：
    `engine not running -> restart`、`no render time -> restart`、
    `render stalled -> restart`、`engine stopped -> restart`、
    `engine restart failed`、`configuration change -> restarting engine`、
    `monitor start failed`、`monitor stopped -> restart`；
  - `queue=` 最大值 > 320 ms；
  - `queue=` 样本数少于 `ELAPSED/7-3`（1800 s → 254）。`queue=` 由 bridge 内的 1 s Timer +
    `>= 5.0 s` 阈值输出，实际间隔为 5–6 s（负载下可到 6.2 s），不是严格 5 秒一条；
  - 队列计数「不增长」的最长墙钟跨度 > 15 s：watcher 每 5 s 采样一次，跨度按 5 s 量化；
    实测跨度 15 s 通过、20 s 判 FAIL，因此实际的检测下限约 20 s；
  - 漂移窗口越界（默认 1800 s 运行）：从第 `DURATION*2/5`（720 s）秒起、300 s 的
    `-readrate 1.0006` 段，只判定 `[起始+60 s, 起始+300 s]`（780–1020 s）的队列样本：
    样本数必须 ≥ 20、每一条都在 80–200 ms、最后一条 ≥ 140 ms。稳定值约 160 ms；只要求
    settle 后的样本，是为了不让前 60 s 的爬升期造成假红。短跑跳过该段并在输出里注明；
  - 出现第二个 `pcm2blackhole`（含 abort 标记）；
  - helper 退出码非 0、`tee` 退出码非 0、ffmpeg 退出码不在 {0, 141}；三段 ffmpeg 分别
    `wait` 并记录退出码，中间段失败不会被最后一段的 0 掩盖；
  - 总耗时 < 1795 s；
  - 缺少 `pcm2blackhole ready:`、`[Bridge] monitor listening on`、启动行
    `[Bridge] audio profile=shirt`，或热切换行 `audio profile=far (live)` /
    `audio profile=shirt (live)`（用 ERE 锚定整行，避免启动行被算两次）；
  - watcher 死亡或最后心跳落后 > 15 s。
- 四态输出：`RESULT: ACCEPTED`（exit 0，1800 s 且未 `--force`）、
  `RESULT: SHORT SOAK PASSED (not 30-minute acceptance)`（exit 0，`--duration` 小于 1800
  的 smoke）、`RESULT: BENCH ONLY (not acceptance)`（用过 `--force`，exit 0）、
  `RESULT: FAILED (...)`（exit 1）。
- **helper exit 0 不等于干净**：stdin EOF 走 `finishAfterDrain()`（stdin 取消处理），
  睡 2.5 s 后 `exit(0)`，即使刚才发生过 watchdog 重启或丢队列。所以只认 `RESULT:` 行，
  不认退出码。
- `[Bridge] engine restart succeeded` 是恢复信号，不是 FAIL；它只在 helper 重试成功后
  出现。两行都在原前缀后追加 `elapsed=<n>ms`，soak 的子串匹配仍按前缀成立。App 的「桥接
  状态」把 `engine restart failed` 标为异常、`monitor start failed` 标为 degraded ready，
  详见 `soundcore-manager/lib/platform/bridge_health.dart`。

`--verify-log DIR` 离线回放：不启动 helper/ffmpeg、不取锁、不写 `DIR`，只读
`DIR/run.log` 与 `DIR/qcounts`；`--check` 或 `--force` 不能与 `--verify-log` 组合（报参数
错误并以 2 退出）。真实运行结束时在 `run.log` 末尾追加
`run-meta: elapsed=<秒>s audio_seconds=<秒>s`：回放时**时长优先以 `run-meta` 为准**，只有
缺失或非法时才回退到 `qcounts` 最后一行的第一列，并在输出中打印
`ELAPSED=… from run-meta` 或 `from qcounts`；判定边界（`duration=`、`short=`、`force=`）
取自 `run.log` 的 run header，header 缺失或不可读时才用命令行默认值。`qcounts` 每行是固定
两列或三列（watcher 每 5 s 写一条）：本次采样出现了新的 `queue=` 样本时写三列
`<elapsed 秒> <queue 行数> <最新 queue ms>`，没有新的 `queue=` 值（包括首条样本之前）只写
两列 `<elapsed 秒> <queue 行数>`，不补造 0 ms；漂移窗口只统计三列（`NF >= 3`）的行。
`run.log` 仍要包含 marker、profile、ready、monitor 行和足够的 `queue=` 样本，否则会因其它
硬规则判 FAIL。漂移样本 120–160 ms 应得 `RESULT: ACCEPTED`（exit 0），300 ms 应得
`RESULT: FAILED`（exit 1，含 drift 断言）；短跑/强制运行分别得 `SHORT SOAK PASSED` /
`BENCH ONLY`，两者都不是验收态。这个模式用来在无设备机器上验证判定逻辑，不能替代真实
1800 s soak。

这个脚本不是 CI，不会接进 `flutter test`；30 分钟真实稳定性只能在部署机上手动验收。

### 短时链路验证（可选，2 秒）

`tone48k.raw` 不入库（`*.raw` 被仓库忽略）；先在自己的机器上生成：

```bash
cd bridge
ffmpeg -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=2" \
  -ac 1 -ar 48000 -f s16le tone48k.raw
ffmpeg -f s16le -ar 48000 -ac 1 -i tone48k.raw -f s16le - | ./pcm2blackhole "soundcore Work"
```

生成的文件是 192000 B = 2.0 s 的 48 kHz 单声道 PCM16。应看到
`pcm2blackhole ready: soundcore Work ...` 且听到 440 Hz。运行前同样要退出 App，否则两个 helper
会同时写同一个设备。

---

## 4. 看门狗人工验收（部署机）

先做原语级验证（终端里跑，不受 App 沙箱限制）：

```bash
cd bridge
swiftc -swift-version 5 -target arm64-apple-macos14.0 -o pcm2blackhole-wdtest main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift \
  -framework AVFoundation -framework CoreAudio

sleep 5 &
PARENT=$!
./pcm2blackhole-wdtest --parent-pid "$PARENT" < <(sleep 30)
echo "helper exit=$?"
```

预期：`sleep` 结束后 2–4 s 内（下一个 2 s 检查点）stderr 出现
`[Bridge] parent <pid> gone; exiting`，进程立即结束。期间 helper 会短暂占用
`soundcore Work`（约 5–7 s），所以先退出 App、确认没有录音。`< <(sleep 30)` 只是把 stdin
保持打开；若 stdin EOF，helper 会走正常的 `finishAfterDrain()` 退出，会掩盖看门狗。

更贴近真实路径的验证（App 沙箱内）：

1. 正常启动 App，让 helper 跑起来（日志有 `helper args parent-pid=`）。
2. 用活动监视器「强制退出」App（模拟崩溃，而不是菜单栏的正常退出）。
3. 2–4 s 内用 `ps -axo pid=,comm=` 应看不到可执行文件 basename 以 `pcm2blackhole` 开头的
   进程（`pgrep -x` 只认精确名字，看不到改名/拷贝的 helper）；否则看 App 日志里的看门狗行。

口径与已知限制：

- **EPERM 视为存活**。如果日志只出现
  `[Bridge] parent check EPERM; treating as alive (watchdog may be inert under sandbox)`
  而始终没有 `gone; exiting`，说明看门狗在该环境里静默失效。这是已知残余风险，不能判为
  通过，要如实记录。
- 终端里跑同一 binary 会给出假阳性：它不受沙箱限制，能正常看到 ESRCH。所以本节第一段
  只证明代码路径，不证明 App 内生效。
- 退出码不承诺：写 stderr 后代码路径是 `exit(0)`，但向没有读端的 stderr 裸写可能触发
  SIGPIPE，使进程以 13 结束。功能契约是「不残留 helper」，不是退出码。
- 不要求毫秒级精度：`kill(pid, 0)` 对未被回收的僵尸父进程仍返回 0，要等 launchd 回收
  （GUI App 通常很快）。PID 复用也可能漏触发，概率极低，当前实现不引入 parent token。

---

## 5. 卸载与回滚

```bash
sudo ./packaging/uninstall.sh            # 只删当前驱动 D3200Mic.driver
sudo ./packaging/uninstall.sh --legacy   # 另删两代历史遗留驱动
```

发布包里的 `dist/uninstall.sh` 是 `packaging/build-installer.sh` 从 `packaging/uninstall.sh`
复制并 `chmod +x` 的随包脚本，内容相同；脚本强制要求 root，未提权会直接退出（随包目录中
用 `sudo bash uninstall.sh` 或 `chmod +x uninstall.sh && sudo ./uninstall.sh`）。脚本先
列出待删路径并要求输入 `yes`；它按 bundle 文件名与 bundle ID 删除当前驱动
`D3200Mic.driver`，`--legacy` 时还会清理历史遗留的 `soundcoreWork.driver` 与
`AnkerMic.driver`（ID 不匹配的 bundle 不按历史遗留处理）。
它不删 `BlackHole2ch.driver`，也不删 App；删除后会自动重载 CoreAudio。

- App 不随卸载删除：需要时手动把 `/Applications/D3200 Bridge.app` 移入废纸篓。
- 回滚到旧版本：重装上一版安装包。注意版本锁步：旧 App 自带旧 helper，二者一致才能工作；
  **不要**只回滚其中一半，否则会得到第 0 节的 `device not found: <pid>` 循环。
- 回滚会改变或保留 UID，取决于目标代（见 §2.1）。回到 `AnkerMic.driver` 时 UID 变化，
  必须重选系统输入/输出与 Typeless 麦克风；回到 `soundcoreWork.driver` 时 UID 不变，但
  仍要确认默认输入。不要用显示名判断回滚后的设备是哪一代。
- 旧 `soundcoreWork.driver` 备份：安装包会删除它。如果还要跑最早那代旧版本，升级前先把
  它备份到 HAL 目录之外：

  ```bash
  ditto /Library/Audio/Plug-Ins/HAL/soundcoreWork.driver \
    ~/Desktop/soundcoreWork.driver.backup
  ```

  旧收据可单独清理：`sudo pkgutil --forget com.soundcore.work.driver`。
- App 容器不随卸载/回滚迁移：当前容器是
  `~/Library/Containers/io.github.lionelsy.d3200bridge`；旧代容器、旧收据与旧 Keychain
  条目的完整说明见 [docs/migrate-from-preview.md](docs/migrate-from-preview.md) 的「App
  容器迁移」。需要保留旧录音时先备份再复制，不要重命名容器目录。权限（蓝牙/麦克风/本地
  网络）与登录项按 bundle ID 记录，换 bundle ID 后要重新授权和重新添加登录项。
- 不要手工 `cp` 到 HAL 目录，也不要跳过驱动签名；安装/卸载只走 pkg 或
  `packaging/uninstall.sh`。

---

## 6. 验收边界（必须如实记录）

本地可以证明的：

- `bash -n bridge/soak-30m.sh`、`swiftc -parse bridge/main.swift bridge/BridgePolicy.swift bridge/BridgeSelfTest.swift bridge/AudioProcessor.swift bridge/DriftResampler.swift`；
- `./bridge/soak-30m.sh --verify-log DIR` 对合成日志复现 `ACCEPTED` / `FAILED` 与漂移断言
  （不需要设备、ffmpeg 或 helper）；
- 参数拼装单测、shutdown 语义、源码契约测试；
- `engine/tests/run.sh` 的 Swift 离线测试、`flutter analyze`、`flutter test` 与打包 / 许可离线门禁。

**只能真机/部署机验收**（当前开发与离线验证环境为 macOS 27.2（Apple Silicon）；以下离线
测试与门禁通过不等于 macOS 14/15 或真实 D3200 音频已验证）：

- **macOS 14 / 15 实机运行** App、桥接与 `pcm2text` helper（本机为 macOS 27.2，未在
  macOS 14/15 实机或虚拟机上运行验证）；
- 真实 BLE 配对、录音开始/暂停/结束、设备端录音自动删除、电量显示；
- Typeless 的实际转写质量、端到端约 1–1.5 s 的固有延迟（设备固件/BLE 缓冲，桥接修不了）；
- 本地转写的真实权重验收：真实 D3200 领夹麦音频（中文 / 中英混合 / 方言）的转写质量、
  速度与内存；3 档 `mlx-community` 模型在真实 App 内的下载、逐文件 SHA-256 校验与目录提交；
  沙盒内 helper 启动与预热；长音频与 30 分钟 soak；自定义镜像；
- 应用内提醒与提示音、默认输入守卫的真实蓝牙耳机切换、Wi-Fi 后端断点续传与热点自动加入
  （含等待关联超时后平台迟到成功落地时的自动切回原网络与切回失败保留记录再重试）、
  桥接回读监听空闲休眠的唤醒时序（设置页已提供对应开关，但真实硬件效果仍需部署机逐项
  验收）；
- Wi-Fi 续传在真实热点下的并发操作：忙碌或准备窗口拒绝重复开始、取消 / 丢弃使准备中的
  续传失效并释放 busy、刷新待续批次后由最新一次启动者胜出（离线控制器测试已覆盖，真机
  热点下的时序仍需逐项验收）；
- 新体验层交互在真实 macOS 窗口与真机上的效果：三栏工作台分栏拖拽 / ← → 微调的手感与
  `listPaneWidth` 跨启动恢复、录音库「上次导出未完成」横幅与 Wi-Fi 热点引导弹窗在真实
  热点下的有界等待 / 自动继续 / 手动凭证回退、主窗口提醒横幅在真实提醒下的排队与 5 s
  自动收起，以及原生主窗口可见性推送（关闭窗口隐藏（`orderOut`）、从菜单栏重开、静默启动、
  最小化）触发的横幅清空 / 恢复不补弹与窗口显示状态一致性、活动录音条 1 Hz 计时、列表
  键盘操作与「减弱动态效果」在真实系统设置下的表现、真实窗口在窄宽与大字号下的弹窗滚动
  与长文本 Tooltip（离线测试只覆盖布局、状态机与文案，不能替代真机观感与系统级行为
  验收）；
- 30 分钟 soak 的真实稳定性、300 s 真实漂移窗口、三段 ffmpeg 的真实时钟精度、锁并发、
  信号清理、TCC 拒绝、`soundcore Work` 驱动在目标机器上的行为；
- App 沙箱下看门狗是否真的能观察到父进程死亡（见第 4 节 EPERM 说明）。

固件 03.56+ 的绑定密钥认证未实现，高于 04.92 基线未验证；离线测试只覆盖软件逻辑，
真实录音豆与部署机上的端到端行为仍需逐项验收。

未覆盖即未通过：没有跑过 soak、没有在部署机上看过看门狗行，就不要在报告里写「已验证」。
离线性能基准（`packaging/ci/run-bench.sh`）只证明无音频设备时的算法与热路径相对基线没有
数量级退化，不覆盖真机音频时序、看门狗或 soak，也不能替代上面的真机项。

对外分发时，安装包同时包含 App 与 GPL-3.0-only 的修改版驱动；两者不链接，App 通过
CoreAudio 写入虚拟设备，是否构成单一作品或聚合需律师确认。许可边界：

- **自有代码与文档（MIT）**：`bridge/`、`packaging/`、`engine/`（本地转写 helper `pcm2text`
  的 Swift MLX 源码、清单、上游补丁、构建脚本与离线测试）、`examples/`、文档，以及
  `soundcore-manager/` 的本地修改与新增，Copyright (c) 2026 Lionelsy，按根
  [LICENSE](LICENSE) 的 MIT 条款授权；本地修改声明见 `soundcore-manager/LICENSE.local`。
- **上游 `soundcore-manager/`（MIT）**：来自 `tacshi/Soundcore`，Copyright (c) 2026
  Rocky Shi，原声明原样保留在 [soundcore-manager/LICENSE](soundcore-manager/LICENSE)。
- **`blackhole-src/` 可构建驱动的代码与构建文件（GPL-3.0-only）**：全文见
  [blackhole-src/LICENSE](blackhole-src/LICENSE)，修改声明见
  [blackhole-src/NOTICE](blackhole-src/NOTICE)；该目录中的上游文档与品牌素材不由本项目
  重新许可，[blackhole-src/README.md](blackhole-src/README.md) 是本项目重写的驱动说明、
  按 MIT 授权，不属于“上游文档与品牌素材不重新许可”之列。
- **图片与品牌素材不在许可授予范围内**：App 图标、App 内产品图、驱动图标、BlackHole 与
  Apple 图片不在本项目的 MIT 或 GPL-3.0-only 授予范围内，权利归各自权利人（见
  [NOTICE](NOTICE) 与 [THIRD-PARTY.md](THIRD-PARTY.md)）。
- **全部软件依赖均采用 OSI 认可的开源许可**：当前依赖树中的全部软件依赖均采用 OSI 认可的开源许可，不含自定义许可、非商业许可或来源许可限制的组件。该句只陈述当前软件依赖树（`soundcore-manager/pubspec.lock`、`engine/Package.resolved`、`LICENSES/pub-dependencies.tsv` 与 `LICENSES/native-dependencies.tsv`）；
  BLE 由 App 内原生 Swift 层直接使用系统框架 CoreBluetooth，不引入第三方 BLE 组件；本地
  转写 helper 是单一 Swift MLX 实现，其第三方 SwiftPM 依赖（`mlx-swift`、`mlx-audio-swift`、
  `swift-transformers`、`swift-huggingface`、`swift-jinja`、`swift-crypto`、`swift-asn1`、
  `swift-collections`、`swift-numerics`、`EventSource`、`yyjson`、`zstd`）为 MIT / Apache-2.0 /
  BSD-3-Clause，官方预编译 `Cmlx.xcframework` 包含 MIT / Apache-2.0 组件，随包的
  `libswiftCompatibilitySpan.dylib` 来自 Swift 工具链；`swift-crypto` 内 vendored 的 XKCP
  （CC0 / 公有领域，不是 OSI 认可许可）未被链接，构建会校验 helper 与 sidecar 符号表中不含
  XKCP / Keccak / Kangaroo / FIPS202 符号；可选下载的 3 档 `mlx-community` 模型目录
  （Apache-2.0 / MIT）不进入仓库、不随仓库捆绑，也不计入依赖树；Material Icons（CC BY 4.0
  字体素材）、图片与品牌素材以及 `blackhole-src/` 中保留的上游文档与素材不在该句范围内。

分发驱动二进制（`D3200Mic-Driver.pkg` 或 `D3200Bridge-Installer.pkg` 内的驱动）时，
必须按 GPLv3 §6 随包提供对应源码或书面 offer；通过 GitHub Release 分发时，release
workflow 会把固定 tag 的源码归档、`LICENSE`、`NOTICE`、`THIRD-PARTY.md` 与
`LICENSES.tar.gz` 放入同一 Release。如果发布者自行分发二进制，上述义务仍由发布者承担。
以上为事实与工程约束，非法律意见；正式发布前建议咨询律师。

# 安装：D3200 Bridge — for soundcore Work（D3200）

> 本项目是第三方、非官方项目，与 Anker Innovations、soundcore、飞书 / Lark 均无关联，
> 未获其背书或授权。设备协议来自社区逆向；固件升级后协议可能失效。

最终链路：

```
soundcore Work（D3200，蓝牙设备）--BLE--> D3200 Bridge（内置桥接）
    --PCM 48 kHz / 16-bit / mono--> 127.0.0.1:17890
    --> pcm2blackhole --> 虚拟麦克风 soundcore Work --> Typeless
```

> **两个同名的 `soundcore Work`**：一个是录音豆广播的**蓝牙设备**名，App 靠它发现硬件；
> 另一个是 `D3200Mic.driver` 提供的**虚拟麦克风**，系统「声音 → 输入」与 Typeless 里
> 看到的是它。两者同名但无关，排查时要先确认你在看哪一个。

本文的身份基准：

| 项 | 值 |
|---|---|
| App | `D3200 Bridge`，bundle ID `io.github.lionelsy.d3200bridge` |
| 驱动 bundle | `D3200Mic.driver`，bundle ID `io.github.lionelsy.d3200mic.driver` |
| 驱动可执行文件 / 图标 | `D3200Mic` / `D3200Mic.icns` |
| 驱动 `CFBundleName` | `D3200 Mic`（bundle 内部值，**不是**虚拟麦克风的显示名） |
| 虚拟麦克风显示名 | `soundcore Work` |
| 一键安装包 | `D3200Bridge-Installer.pkg` |
| 独立驱动包 | `D3200Mic-Driver.pkg` |
| 版本 | `1.1.5+7`（首个公开版本记为 `1.1.5`） |

本文的构建、打包与卸载命令都在**仓库根目录**执行（只有「单独调试」一节会进入子目录）。
公开树已经包含构建所需的全部输入：`packaging/product.env`、驱动图标
`blackhole-src/BlackHole/D3200Mic.icns`、根 `LICENSE`/`NOTICE`/`THIRD-PARTY.md`/
`LICENSES/` 与测试夹具；干净检出即可按本文构建。源码已经包含全部改动，不需要先 clone
上游，也不需要打任何补丁。

---

## 方式 A：安装你自己构建的 pkg

首发**不提供**预构建安装包，也没有 Release 二进制资产。本节描述的是「已经在本机构建出
pkg 之后」的安装流程；pkg 只能按方式 B 构建。`dist/` 里的文件是构建产物，不是发布包。

**使用别人构建好的 pkg 时**，目标机器不需要 Xcode、Flutter、Swift 或任何开发环境；
安装包只携带二进制。只有一台 Mac 的用户必须同时充当构建机，按方式 B 安装 Xcode 15+、
Flutter 3.50.0 与 CocoaPods 后再构建。

### 1. 准备安装包

在构建机（仓库根目录）执行：

```bash
./packaging/build-driver.sh
./packaging/build-installer.sh --build-app
```

- `build-driver.sh`：用 `xcodebuild` 构建 universal 的 `D3200Mic.driver`，ad-hoc 签名，
  产出 `dist/r4/D3200Mic.driver` 与 `dist/r4/D3200Mic-Driver.pkg`。只构建，不安装，
  不需要 `sudo`。
- `build-installer.sh --build-app`：先构建 App，再编译 universal 桥接并嵌入，重签 App，
  最后打包驱动与 App。末尾自动运行 `packaging/verify-r4.sh --require-deployable`；
  失败时删除 `dist/build-manifest.txt` 与 `dist/SHA256SUMS`，这份 `dist/` 不能安装。

> App 与安装包的名字来自 `packaging/product.env`，但它只负责打包与产物命名。App bundle
> 内的 `PRODUCT_NAME`（`soundcore-manager/macos/Runner/Configs/AppInfo.xcconfig`）与
> `CFBundleDisplayName`（`soundcore-manager/macos/Runner/Info.plist`）也必须同步；
> `build-installer.sh` 会校验 staged App 的 `CFBundleIdentifier` / `CFBundleName` 与
> `APP_BUNDLE_ID` / `APP_DISPLAY_NAME` 一致，不一致会直接失败。构建后以 `dist/` 里的
> 实际文件名为准。

### 2. 产物

`dist/` 下应当有：

```
D3200 Bridge.app            # Release App（桥接已内置）
D3200Bridge-Installer.pkg   # 一键安装：驱动 + App
D3200Mic-Driver.pkg         # 只安装/修复虚拟麦克风驱动
安装说明.txt                # 给最终用户的说明
uninstall.sh                # 卸载脚本（与 packaging/uninstall.sh 逐字节一致）
build-manifest.txt          # 构建指纹；只有通过 --require-deployable 才保留
SHA256SUMS                  # 校验清单
r4/D3200Mic.driver          # 驱动 bundle（构建产物）
```

`dist/archive/<时间戳>/` 是构建前隔离的旧产物，**不要双击**。

`dist/` 不随仓库跟踪；`SHA256SUMS` 覆盖一键包、驱动包、安装说明、`uninstall.sh` 与
存在的 `build-manifest.txt`。把整个 `dist/` 或其中的 pkg 拷到目标 Mac；只拷部分文件时
`shasum -a 256 -c` 会因缺文件而失败，这时只能做「已拷文件未损坏」的弱校验。

### 3. 安装

1. **先退出菜单栏里正在运行的旧版本 App**，否则旧桥接仍指向旧设备名，安装后会反复
   `device not found`。
2. 双击 `D3200Bridge-Installer.pkg`，输入管理员密码。若 pkg 被 Gatekeeper 拦截，
   右键 pkg → **打开**（详见下方 §4）。
   也可以在终端执行（在 `dist/` 目录里）：

   ```bash
   sudo installer -pkg "D3200Bridge-Installer.pkg" -target /
   ```

3. 安装包会：
   - 把 `D3200Mic.driver` 放到 `/Library/Audio/Plug-Ins/HAL/`；
   - 按 bundle 文件名与 bundle ID 清理历史遗留的 `soundcoreWork.driver` 与
     `AnkerMic.driver`（详见「升级与迁移」），**不会**删除 `BlackHole2ch.driver`；
   - 重载 CoreAudio（`killall coreaudiod`）；
   - 把 `D3200 Bridge.app` 装到 `/Applications`。
4. 装完重新打开 App，让它重新查找设备。系统默认输入可能回落；需要重新选择
   `soundcore Work`（虚拟麦克风，Typeless 同理）。

### 4. Gatekeeper

安装包（pkg）未签名、未公证，App 与驱动是 ad-hoc 签名（没有 Developer ID）。pkg 和
App 首次打开都可能被 Gatekeeper 拦截：

- **pkg**：在 Finder 里右键 `D3200Bridge-Installer.pkg` → **打开**。较新的 macOS 可能
  在右键菜单里没有「打开」：macOS 12 到 **系统偏好设置 → 安全性与隐私**，macOS 13+
  到 **系统设置 → 隐私与安全性**，在「已阻止使用…」提示旁点 **仍要打开**，确认后再
  双击 pkg；或在终端执行 `sudo installer -pkg …`（见上文）。
- **App**：在 Finder 里右键 App → **打开**；或到 **安全性与隐私（macOS 12）/
  隐私与安全性（macOS 13+）** → 点 **仍要打开**。
- **先核对构建**：确认 `shasum -a 256 -c SHA256SUMS` 全 OK，再检查签名状态
  （未签名/adhoc 是当前预期，不是错误）：

  ```bash
  cd "/path/to/dist"
  shasum -a 256 -c SHA256SUMS
  pkgutil --check-signature "D3200Bridge-Installer.pkg"   # 预期 Status: no signature
  codesign -dv "/Applications/D3200 Bridge.app"           # 预期 Signature=adhoc
  ```

  如果哈希不符、签名状态与你的构建记录不一致，不要安装。

没有 Developer ID 无法消除该提示；按上面的方式放行本次安装即可。不要为了安装而关闭
SIP 或 Gatekeeper。`SHA256SUMS` 只能证明文件与清单一致，不能证明来源可信。

### 升级与迁移

驱动已经用过三代；**判断历史遗留只能依据 bundle 文件名与 bundle ID，不能依据显示名**，
因为最早那代驱动的显示名恰好也是 `soundcore Work`，与现在的新驱动同名。

| 代 | bundle 文件 | bundle ID | 显示名 | 派生 UID |
|---|---|---|---|---|
| 最早 | `soundcoreWork.driver` | `com.soundcore.work.driver` | `soundcore Work` | `soundcore Work_UID` |
| 第二代 | `AnkerMic.driver` | `com.anker.ankermic.driver` | `Anker Mic`（与现在不同） | 旧 UID（由旧驱动名派生） |
| 当前 | `D3200Mic.driver` | `io.github.lionelsy.d3200mic.driver` | `soundcore Work` | `soundcore Work_UID` |

- 安装包的 preinstall 会按「文件名 + bundle ID」识别并清理 `soundcoreWork.driver` 与
  `AnkerMic.driver`。`packaging/uninstall.sh` 默认只删当前驱动，加 `--legacy` 时才连同
  这两代历史驱动一起清理。两者都不会按显示名删除任何东西。
- 文件名像旧驱动、但 bundle ID 不匹配的 bundle **不会**被当作历史遗留删除；preinstall
  会以非零状态**中止安装**（安装包设置了 `require-scripts="true"`，不会写入 payload）。
  先人工确认它的来源，把冲突 bundle 移出 HAL 目录（例如用 Finder 移到废纸篓，或
  `sudo mv` 到你自己的备份目录），再重新运行安装；不要对 HAL 目录执行 `rm -rf`。
- 安装前 HAL 目录里存在同名软链接时，脚本不会跟随/删除它，会**中止安装**并提示；
  人工确认后移走该软链接，再重新运行安装。

**UID 会随驱动名变化。** UID 由驱动的 `kDriver_Name` 派生：当前驱动的设备 UID 是
`soundcore Work_UID`。因此：

- **从第二代 `AnkerMic.driver` 升级**：UID 从旧值变为 `soundcore Work_UID`。系统默认
  输入、默认输出（如果曾选它）与 Typeless 里的旧条目都会失效；安装后必须重新选择：
  系统「声音 → 输入」选 `soundcore Work`，需要时把系统输出也重选；Typeless 选
  `Auto-detect (soundcore Work)` 或 `soundcore Work`。只改显示名不会自动迁移这些选择。
- **从最早 `soundcoreWork.driver` 升级**：UID 仍是 `soundcore Work_UID`，通常不需要重选；
  但 bundle 文件名与 bundle ID 已经改变，安装器会移除旧 bundle、放入新 bundle，升级后
  仍应打开声音设置确认默认输入没有回落。
- **回滚**：反向同样成立。回滚到 `AnkerMic.driver` 时 UID 会变回旧值，必须重新选择输入/
  输出与 Typeless 麦克风；回滚到 `soundcoreWork.driver` 时 UID 不变，但同样要确认系统
  默认输入。不要只回滚 App 或只回滚驱动，二者版本必须配套。

**App 数据容器不会自动迁移。** App 的沙箱容器由 bundle ID 决定：

| App 代 | bundle ID / 容器 |
|---|---|
| 最早 | `com.anker.ankerRecorder`（旧名 `安克录音豆`） |
| 预览 | `dev.d3200.bridge`（预览版 `D3200 Bridge`） |
| 当前 | `io.github.lionelsy.d3200bridge` |

- 升级到当前 App 后，新容器是
  `~/Library/Containers/io.github.lionelsy.d3200bridge`；旧容器不会自动搬过来。
- 需要保留旧录音/设置时：先完全退出旧 App，备份旧容器里的
  `Data/Documents/AnkerRecorder`（本地录音、设置、转写等）；打开一次新 App 让系统创建
  新容器，再把备份内容复制到新容器的 `Data/Documents/AnkerRecorder`。**不要直接重命名
  容器目录**，容器元数据与 bundle ID 绑定。
- ASR 密钥保存在 Keychain。新 App 首次读取时会依次检查两个旧 service
  `com.anker.ankerRecorder.asr` 与 `dev.d3200.bridge.asr`，把找到的密钥只读一次并迁移到
  新 service `io.github.lionelsy.d3200bridge.asr`；删除密钥时会同时清除旧条目。两个旧
  条目都不存在时，设置页显示未配置，重新填写即可。容器里的 `AnkerRecorder` 是内部目录
  名，保持不变是为了数据兼容，不代表产品名。

**安装收据（receipts）需要分别处理。** 当前安装会写入：

```text
io.github.lionelsy.d3200bridge        # App 组件
io.github.lionelsy.d3200mic.driver    # 驱动组件
```

历史收据不会自动消失。需要清理时先列出再逐个 forget（只删除确实存在的）：

```bash
pkgutil --pkgs | grep -E 'ankerRecorder|d3200|soundcore|ankermic'
sudo pkgutil --forget com.anker.ankermic.driver
sudo pkgutil --forget com.soundcore.work.driver
# 旧 App 的收据（如果 pkgutil --pkgs 里存在）：
sudo pkgutil --forget com.anker.ankerRecorder
sudo pkgutil --forget dev.d3200.bridge
```

**权限（TCC）与登录项按 bundle ID 记录。** bundle ID 变化后，旧的蓝牙、麦克风、本地
网络授权不会自动继承：

- 首次启动新 App 时重新允许**蓝牙**与**麦克风**；首次 Wi-Fi 导出时允许**本地网络**。
- 如果开启过「登录时自动启动」，旧登录项指向旧 App；macOS 12 到 **系统偏好设置 →
  用户与群组 → 登录项**，macOS 13+ 到 **系统设置 → 通用 → 登录项**，移除旧条目，
  再在新 App 的设置里重新开启。
- 旧 App 留在 `/Applications` 时先退出并移入废纸篓，避免两个 App 争用 17890 端口。

升级后建议核对：

```bash
ls -l /Library/Audio/Plug-Ins/HAL/            # 只应有 D3200Mic.driver（以及其它厂商驱动）
pkgutil --pkgs | grep -E 'd3200|soundcore|ankermic'
system_profiler SPAudioDataType | grep -A2 'soundcore Work'
```

`system_profiler` 里应当只有**一个** `soundcore Work` 音频设备；如果旧驱动仍在，说明
清理没有完成，先退出 App、确认 bundle 文件名与 ID，再重跑安装/卸载。不要用显示名判断
哪个是旧驱动。

---

## 方式 B：从源码构建

### 前提

**构建机**

- macOS **13.5 及以上**（Xcode 15 的最低宿主；更高版本 Xcode 以 Apple 的要求为准）。
- **Xcode 15 或更新**（含 `xcodebuild`）与 Command Line Tools（`swiftc`、`pkgbuild`、
  `productbuild`、`codesign` 等）。Flutter 3.50 工具链的最低检查是 Xcode 15。
- **Flutter 3.50.0**（stable）。`pubspec.lock` 要求 Flutter ≥ 3.47.0、Dart ≥ 3.13.0，
  但 **3.47–3.49 未在本项目验证**。安装说明见
  <https://docs.flutter.dev/get-started/install/macos>，用 `flutter --version` 核对。
- CocoaPods：`flutter build macos` 会触发 `pod install`，首次需要联网。
- 可选：`ffmpeg`，用于自测桥接。

**必需输入文件（均已在公开树中）**

以下文件缺一不可，打包脚本会 fail-closed：

| 路径 | 用途 | 缺失时的行为 |
|---|---|---|
| `packaging/product.env` | 产物名、bundle id、驱动名 | 打包与校验脚本直接退出 |
| `blackhole-src/BlackHole/D3200Mic.icns` | 驱动图标 | 驱动构建直接失败 |
| `LICENSE`、`NOTICE`、`THIRD-PARTY.md`、`LICENSES/` | 随 App/dist 分发的许可材料 | 打包脚本在签名前检查，缺失即拒绝出包 |

这些输入都在公开树里被跟踪；干净检出不需要补文件，也不需要额外补丁。如果构建仍
报告缺件，先检查检出是否完整，而不是从私有归档补齐。

### 构建步骤

在仓库根目录，按顺序执行：

```bash
./packaging/build-driver.sh
./packaging/build-installer.sh --build-app
```

- **不要**先 `cd soundcore-manager` 再回来调用 `packaging/` 里的脚本；两步都从仓库根目录
  执行。
- **不要**先手动 `cd soundcore-manager && flutter build macos --release`，再跑
  `build-installer.sh`。`--build-app` 自己会做一次 release 构建；重复构建浪费时间，
  而且手动 `flutter build` 不会重编/重嵌 helper，容易留下旧的 `pcm2blackhole`。

### 为什么用 `--build-app`

`build-installer.sh` 默认**不调用 Flutter**：它会复用已有 Release App，并检查该 App 的
Dart AOT 镜像里是否含 `helper args parent-pid` 与 `--parent-pid` 标记。没有 Release App，
或 App 是旧版本（缺这些标记）时，脚本会拒绝打包并提示改用 `--build-app`。

`--build-app` 是唯一会运行 Flutter 的路径：它总是构建默认位置的 Release App，再把
universal 桥接放进去并重签。因此首次构建或部署构建应直接使用它。

### 产物

与方式 A 相同，产物在 `dist/`。校验与安装包结构的细节见
[packaging/README.md](packaging/README.md)。部署机验收、30 分钟 soak 与回滚步骤见
[DEPLOYMENT.md](DEPLOYMENT.md)。

### 单独调试 App 或桥接

只调试 App（不生成安装包）：

```bash
cd soundcore-manager
flutter pub get
flutter build macos --debug
```

> 单独 `flutter build` **不会**重编/重嵌 `Contents/Resources/pcm2blackhole`；它保留上一次
> 嵌入的二进制（可能是旧版）。发布或验收必须走 `build-installer.sh --build-app`。

只调试桥接（需要先装好驱动，不需要启动 App）：

```bash
cd bridge
swiftc -swift-version 5 -o pcm2blackhole main.swift AudioProcessor.swift DriftResampler.swift \
  -framework AVFoundation -framework CoreAudio
ffmpeg -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=2" \
  -ac 1 -ar 48000 -f s16le ./tone48k.raw
ffmpeg -re -f s16le -ar 48000 -ac 1 -i ./tone48k.raw -f s16le - | ./pcm2blackhole
```

`pcm2blackhole --tcp 127.0.0.1:17890` 是 TCP **客户端**；17890 的监听方是 App 的
PcmTap，而 App 启动时也会拉起自己的内置 helper 写同一个 `soundcore Work`。所以不要
为了调试再启动第二个 helper。`--tcp` 只适用于你有**独立的** 17890 数据源、且 App
内置 helper 不写同一设备的场景；否则用上面的 stdin 模式。只装驱动不会产生 17890
数据。测试音的生成方法见 [bridge/README.md](bridge/README.md) 的「自测（不接录音豆）」。

`--self-test` 可在没有音频设备的机器上跑纯逻辑自检。更多参数见
[bridge/README.md](bridge/README.md)。

---

## 首次配置

1. 打开 `/Applications/D3200 Bridge.app`。
2. 按系统提示允许**蓝牙**和**麦克风**权限。Wi-Fi 批量导出首次使用时还会请求
   **本地网络**权限。
3. **系统偏好设置（macOS 12）/ 系统设置（macOS 13+）→ 声音 → 输入**：选择
   **`soundcore Work`**（这是虚拟麦克风，不是蓝牙设备）。
4. Typeless 麦克风：选择 **`Auto-detect (soundcore Work)`** 或 **`soundcore Work`**；
   并在 Typeless 自己的权限设置里确认它有麦克风权限（部分版本还需要辅助功能权限）。
5. 给录音豆开机/唤醒，关闭手机蓝牙（或至少关闭飞书），在 App 里连接
   `soundcore Work`（蓝牙设备），然后点录音。设备不在可发现状态时扫描不到；可以先放回
   充电盒再取出，或在手机 App 里解绑后重试。
6. 允许 App 启动内置桥接，不需要终端、`nc` 或任何脚本。App 启动时就会监听
   `127.0.0.1:17890`，但只有设备处于录音状态时才会有 PCM 数据；空闲时连接不会收到
   音频。

### 可选：实时转写

App 的「实时转写」默认关闭，且只连接**用户自行配置或自建**的 OpenAI 兼容 ASR 服务
（本地或云端）：

- App 不安装模型、不启动本地 ASR 运行时、不下载权重；服务不可用时只影响转写，不影响录音和
  虚拟麦克风。
- **ASR 服务的实现与部署材料不在本仓库中。** App 侧功能代码保留，但它属于可选功能，
  不是麦克风链路的必需部分。
- 在 App 设置页填写服务根地址（不要带 `/v1`）、模型与语言，保存后按需开启。
- 使用云端 ASR 时音频会离开本机，受服务商条款约束。

---

## 菜单栏与后台行为

App 以菜单栏模式运行：Dock 里没有图标，菜单栏右侧有状态图标。

- 菜单包含：显示主窗口、开始录音 / 暂停 / 继续 / 结束、声场模式、连接设备、退出。
- **结束录音**会真正结束设备端当前文件（不是暂停），随后触发「用完删除设备录音」的判定。
- 声场模式：`远端` / `衣领` / `贴嘴`，也可以在设置页切换；只处理虚拟麦克风输出。
- 设置 → 录音保留 → **用完删除设备录音**（默认开）：只删除 App 自己开始、自己结束、
  且本地副本完整的实时会话；设备按键开始/停止、暂停、断连的录音保留。
- 关闭窗口只是隐藏；蓝牙连接、录音和桥接继续在后台。

## 日志与排查

桥接日志写在 App 容器内（bundle ID 为 `io.github.lionelsy.d3200bridge`）：

```
~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Library/Logs/soundcore-bridge.log
```

本地录音默认在同一个容器的 `Data/Documents/AnkerRecorder/exports`。`AnkerRecorder` 是
内部目录名，保持这个名称是为了数据兼容，不代表产品名。

在 Finder 中打开 `~/Library/Containers/`，进入对应 App 的容器即可找到。正常的启动日志
包含类似下面的行：

```
[Bridge] helper args parent-pid=<pid>
pcm2blackhole ready: soundcore Work id=… out=48000.0Hz/2ch
[Bridge] connected to 127.0.0.1:17890
[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch
```

没有 `parent-pid` 行说明跑的还是旧 App；没有 `connected` / `ready` 说明 helper 或驱动
没有就绪。

- 三个轴（engine / TCP / readback）都正常时，App 才显示桥接「正常」；这三个词的
  含义见 [README.md](README.md#术语)。
- `device not found`、`engine start failed`、`helper exited` 表示异常；
  `monitor start failed` 表示降级运行。
- 出现 `no-hear` 说明桥接检测到输出无声并自动恢复过；先确认设备仍在录音、系统输入
  和 Typeless 都选了 `soundcore Work`（虚拟麦克风），再检查 App 是否有麦克风权限。
- **Typeless 每 2–4 秒顿一下**：常见原因是 App 缺少麦克风权限，readback monitor 的
  输入 tap 静音，watchdog 周期性误判「输出无声」并重启引擎。到
  **安全性与隐私（macOS 12）/ 隐私与安全性（macOS 13+）→ 麦克风** 重新勾选
  `D3200 Bridge`，完全退出再打开 App。
- 17890 被占用时：`lsof -nP -iTCP:17890`。注意 App 启动即监听该端口（空闲时没有
  PCM 数据），看到 LISTEN 不等于出错。

## 卸载

**源码路径**（推荐，不依赖是否构建过安装包）：[`packaging/uninstall.sh`](packaging/uninstall.sh)

```bash
sudo ./packaging/uninstall.sh
```

脚本会先列出待删路径并要求输入 `yes`；默认按 bundle 文件名与 bundle ID 只删除当前驱动
`D3200Mic.driver`，加 `--legacy` 时还会清理历史遗留的 `soundcoreWork.driver` 与
`AnkerMic.driver`（bundle ID 不匹配的 bundle 不会被当成历史遗留删除）。它只删除 HAL
里的驱动并重载 CoreAudio：

- **不会**删除 App。需要卸载 App 时，手动把 `/Applications/D3200 Bridge.app` 移入
  **废纸篓**（不要用 `rm -rf`；确认路径后再删，废纸篓还可恢复）。旧版本可能叫
  `/Applications/安克录音豆.app`，同样移入废纸篓；它不是当前 App 的卸载对象。
- **不会**删除 `BlackHole2ch.driver`（如果你装过官方 BlackHole）。
- **不会**删除 App 容器、本地录音或日志。

`dist/uninstall.sh` 在构建时由 `build-installer.sh` 从 `packaging/uninstall.sh` 复制，
内容与后者逐字节一致；`dist/` 本身不随仓库跟踪。

### 只卸载驱动 vs 完全移除

**只卸载驱动**：运行上面的 `packaging/uninstall.sh`。App、容器数据、本地录音和日志都
保留，重新装驱动后还能继续用。

**完全移除（可选，按需逐项）**：

1. 退出 App：`osascript -e 'quit app "D3200 Bridge"'`（旧版用 `安克录音豆`）。
2. 如果开启过「登录时自动启动」，到 **系统偏好设置（macOS 12）→ 用户与群组 →
   登录项**，或 **系统设置（macOS 13+）→ 通用 → 登录项**，移除 `D3200 Bridge`。
3. 运行 `sudo ./packaging/uninstall.sh --legacy` 删除 HAL 驱动（含历史遗留）。
4. 把 `/Applications/D3200 Bridge.app`（以及旧名 `安克录音豆.app`）移入废纸篓。
5. 删除 App 容器（**内含本地录音、日志、设置与可能保存的 ASR 密钥**）：

   ```
   ~/Library/Containers/io.github.lionelsy.d3200bridge
   ```

   删除前先确认里面没有你要保留的录音。旧代 App 的容器是
   `com.anker.ankerRecorder`（旧名 `安克录音豆`）与 `dev.d3200.bridge`（预览版）；
   它们不归当前 App 使用，需要清理时单独处理，不要为了清理新 App 误删旧数据。
6. 如需要，清理安装收据：

   ```bash
   sudo pkgutil --forget io.github.lionelsy.d3200bridge
   sudo pkgutil --forget io.github.lionelsy.d3200mic.driver
   # 历史收据（仅当 pkgutil --pkgs 里存在）：
   sudo pkgutil --forget com.anker.ankermic.driver
   sudo pkgutil --forget com.soundcore.work.driver
   sudo pkgutil --forget com.anker.ankerRecorder
   sudo pkgutil --forget dev.d3200.bridge
   ```

App 容器、本地录音与日志不会由 `uninstall.sh` 自动删除；`pkgutil` 收据也不会自动
消失。以上步骤只影响本机，不会动设备端录音。

## 常见问题

| 现象 | 处理 |
|---|---|
| 声音设置里没有 soundcore Work（虚拟麦克风） | 按顺序试：① `sudo killall coreaudiod` 等几秒；② 重装 `dist/D3200Mic-Driver.pkg`；③ 注销并重新登录。仍没有时看 `system_profiler SPAudioDataType` 与驱动签名。注意这里说的是音频设备，不是蓝牙列表里的同名硬件 |
| 日志反复 `device not found: soundcore Work` | 安装后没有重启 App（旧进程仍指向旧名），或驱动没装；也可能是旧 `soundcoreWork.driver` 残留，按「升级与迁移」核对 bundle 文件名与 ID |
| App 里扫描不到录音豆 | 确认录音豆已开机/唤醒且不在手机飞书里占用；关闭手机蓝牙/飞书；给录音豆重新上电或放回充电盒再取出；仍不行时在手机 App 解绑后重试；检查蓝牙权限 |
| App 里连不上录音豆 | 关闭手机蓝牙/飞书；检查蓝牙权限；重启录音豆 |
| Typeless 没出字 | 系统输入和 Typeless 麦克风都要选 `soundcore Work`（虚拟麦克风）；确认设备正在录音；确认 Typeless 自己有麦克风权限（部分版本还要辅助功能权限） |
| Typeless 每 2–4 秒顿一下 | 常见原因是 App 缺少麦克风权限，readback watchdog 周期性重启；到「安全性与隐私（macOS 12）/ 隐私与安全性（macOS 13+）→ 麦克风」勾选 `D3200 Bridge`，完全退出再打开 |
| 升级后系统默认输入/输出变了，或 Typeless 里的麦克风消失 | 驱动 UID 变化；按「升级与迁移」重新选择 `soundcore Work` 与 `Auto-detect (soundcore Work)` |
| Wi-Fi 导出失败/连不上设备热点 | 首次导出允许 App 的「本地网络」权限；确认手机没有抢占设备；导出完成后确认设备热点已关闭 |
| 有数据但没声音 | 看桥接日志是否有 `no-hear`；确认设备仍在录音、系统**输入**选的是 `soundcore Work`；不行就完全退出再打开 App |
| Typeless 结尾少一两个字 | 端到端约 1–1.5 s 固定延迟（设备固件/BLE 缓冲）；说完稍等再结束，或改用设备录音后转写 |
| 设备里还留着刚才的录音 | 确认「用完删除设备录音」已开；App 未参与或未通过完整性判据的录音不会自动删 |
| 安装包被 Gatekeeper 拦住 | 右键 pkg → 打开；较新 macOS 没有「打开」时到「安全性与隐私（macOS 12）/ 隐私与安全性（macOS 13+）」点「仍要打开」；App 被拦时同样处理 |
| 装了别的 BlackHole，设备名混淆 | 本项目只使用 `soundcore Work`（虚拟麦克风）；不要使用聚合设备，也不要选 `BlackHole2ch` |

## 许可证

- **自有代码采用 MIT**：`bridge/`、`packaging/`、文档，以及 `soundcore-manager/` 的
  本地修改与新增部分，版权为 **Copyright (c) 2026 Lionelsy**。根 [LICENSE](LICENSE)
  是 MIT 全文加适用范围说明，[NOTICE](NOTICE) 记录归因与排除项。
- **`blackhole-src/` 中可构建驱动的代码与构建文件按 GPL-3.0-only 授权**：BlackHole
  0.7.1 的修改版；GPL 范围包括 `BlackHole/` 下的 C 源码与 plist、Xcode 工程及其
  workspace/scheme、`BlackHoleTests/`、`Installer/` 与 `Uninstaller/` 下的安装/卸载
  脚本，并带修改声明；完整许可见 [blackhole-src/LICENSE](blackhole-src/LICENSE)。
  该目录中的上游文档与品牌素材（如 `CHANGELOG.md`、`VERSION`、`Images/`、
  `BlackHole.icns`）不由本项目重新许可。
- **`blackhole-src/README.md`** 是本项目重写的驱动说明，不是上游 README，作为仓库
  文档按 MIT 授权。
- **`soundcore-manager/` 上游代码保持 MIT**：来自
  [tacshi/Soundcore](https://github.com/tacshi/Soundcore)
  （Copyright (c) 2026 Rocky Shi），上游声明原样保留在
  [soundcore-manager/LICENSE](soundcore-manager/LICENSE)。
- **图片不在本项目许可授予范围内**：App 图标、App 内产品图与驱动图标呈现
  Anker / soundcore 产品与品牌；`blackhole-src/Images/` 含 BlackHole 品牌素材与 Apple
  系统截图。权利归各自权利人。
- **FlutterBluePlus 2.3.10**：FlutterBluePlus License 1.5（非 OSI），个人、非营利与
  经认证的教育机构免费；任何营利使用（含个人商业使用）需要商业许可，禁止再许可。
  本项目按非商业项目维护。
- 其余依赖（libopus、Flutter/Dart、Material Icons、pointycastle/scrypt 等）的完整
  声明见 [THIRD-PARTY.md](THIRD-PARTY.md) 与 [LICENSES/](LICENSES/)。
- 分发驱动二进制时，按 GPL-3.0-only 随包提供对应源码或书面 offer，见
  [THIRD-PARTY.md](THIRD-PARTY.md) 的 GPL 章节。首发只发源码，不涉及驱动二进制的对外
  分发。

以上是事实与许可范围说明，不构成法律意见；对外分发前建议咨询律师。

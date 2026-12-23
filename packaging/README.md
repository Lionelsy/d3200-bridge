# 打包与安装包

本目录负责构建、校验、安装与卸载 macOS 侧的全部产物。**使用别人已构建好的 pkg 时**，
目标机器不需要 Xcode、Flutter、Swift 或任何开发环境；所有东西在打包时编译好，安装包只
携带二进制。GitHub Releases 的未签名、未公证二进制资产由
`.github/workflows/release-build.yml` 从冻结 tag/SHA 构建（`v1.2.0` 起的已发布 tag，
当前已发布的是 `v1.4.0`，legacy 为 `v1.3.0`），经 `.github/workflows/release-upload.yml` 只上传到 Draft 后人工发布，
流程见 [../docs/RELEASING.md](../docs/RELEASING.md)。当前已发布 `v1.4.0`（2026-12-23，
tag 指向提交 `a30abf7`，arm64-only、macOS 14.0+，含 `pcm2text`）；legacy `v1.3.0` tag
（提交 `f3fab08`）的发布二进制按其冻结源码构建，为 universal（arm64 + x86_64）、
macOS 12.0+。当前工作树（源码版本 `1.4.0+15`）的构建脚本与产物只面向 Apple Silicon（arm64）
与 macOS 14.0 及以上（见下段）；`v1.4.0` tag 已存在且不可移动，下一次发布需按
`RELEASING.md` 先升高 `pubspec.yaml` 短版本号并创建新 tag。需要从源码构建或 Release 资产
不可用时，按 [../docs/install-from-source.md](../docs/install-from-source.md) 安装
Xcode 26.4+（Swift 6.3+）、Flutter 3.50.0 stable、CocoaPods 与固定输入构建环境（不需要
CMake，也不需要 Metal Toolchain）后构建。

**构建机器与目标平台**：构建机需要 Apple Silicon（arm64）上的 macOS 26.2+（Xcode 26.4 的
系统要求）、Xcode ≥ 26.4（Swift ≥ 6.3）、Flutter 3.50.0 stable、CocoaPods 以及 `git`/`curl`/`tar`/`unzip`/`shasum`/`lipo`/
`codesign`/`strip`；首次构建需联网获取固定版本输入。当前工作树（`1.4.0+15` / `v1.4.0` 起）的产物只面向 **Apple Silicon（arm64）与
macOS 14.0 及以上**：App、驱动、桥接与 `pcm2text` 均为 arm64-only（minos 14.0），安装包
Distribution 限定 `hostArchitectures="arm64"` 与 `<os-version min="14.0"/>`，不产出
x86_64 slice，也不支持 Intel Mac；`v1.4.0` 及之后的发布资产为 arm64-only、macOS 14.0+，legacy `v1.3.0` tag 的发布资产为 universal、macOS 12.0+。

构建阶段全部在本地完成，**不需要 `sudo`**；只有安装/卸载驱动才需要提权。

> **当前状态：**`packaging/product.env`、驱动图标
> `blackhole-src/BlackHole/D3200Mic.icns` 与根 `LICENSE`、`NOTICE`、`THIRD-PARTY.md`、
> `LICENSES/` 都已入库，干净检出即可构建。`dist/` 被 `.gitignore` 忽略，可能残留上一代产品名构建的旧
> 产物；`build-driver.sh` 会先把它们移进 `dist/archive/<YYYYmmdd-HHMMSS>/` 再构建。

项目总览见 **[../README.md](../README.md)**，安装与首次配置见 **[../INSTALL.md](../INSTALL.md)**，公开文档索引见 **[../docs/README.md](../docs/README.md)**。

## 产品身份

| 项 | 值 |
|---|---|
| App 显示名 / bundle | `D3200 Bridge` / `io.github.lionelsy.d3200bridge` |
| 一键安装包 | `D3200Bridge-Installer.pkg` |
| 驱动 bundle | `D3200Mic.driver` / `io.github.lionelsy.d3200mic.driver` |
| 驱动可执行文件 / 图标 | `D3200Mic` / `D3200Mic.icns` |
| 独立驱动包 | `D3200Mic-Driver.pkg` |
| 虚拟麦克风显示名 | `soundcore Work`（与蓝牙设备同名，但不是同一个东西） |

蓝牙录音豆自己广播的名字就是 `soundcore Work`；`D3200Mic.driver` 提供的虚拟麦克风
也显示为 `soundcore Work`。两者同名是有意为之：系统输入和 Typeless 里看到的
`soundcore Work` 是虚拟麦克风，蓝牙设置里看到的 `soundcore Work` 是录音豆。

历史遗留驱动只按 **bundle 文件名 + `CFBundleIdentifier`** 识别，绝不按显示名：
`soundcoreWork.driver`（`com.soundcore.work.driver`）与 `AnkerMic.driver`
（`com.anker.ankermic.driver`）。当前虚拟麦克风与最早那代驱动显示名相同，UID 也由名字
派生而相同，所以显示名、`CFBundleName` 和 UID 都不能用来判断旧驱动。公开树不包含任何
旧驱动 bundle，只保留 `packaging/driver/DEPRECATED.md` 作说明。

## 构建

在仓库根目录执行：

```bash
./packaging/build-driver.sh        # 产出 dist/r4/D3200Mic.driver + dist/r4/D3200Mic-Driver.pkg
./packaging/build-installer.sh --build-app
```

- `build-driver.sh`：用 `xcodebuild` 构建 arm64-only、macOS 14.0 的驱动（`ARCHS=arm64`、
  `MACOSX_DEPLOYMENT_TARGET=14.0`），把 bundle 与内部可执行文件改名为 `D3200Mic.driver` /
  `D3200Mic`，写 plist（`CFBundleName` 为 `D3200 Mic`）、ad-hoc 重签、校验架构与 minos，
  再 `pkgbuild` 出 `D3200Mic-Driver.pkg`。
- `build-installer.sh`：默认复用已有 Release App；`--build-app` 才会先在
  `soundcore-manager/` 里执行一次 `flutter build macos --release`，然后用
  `swiftc -O -swift-version 5 -target arm64-apple-macos14.0` 编译 arm64 桥接并嵌入、
  ad-hoc 重签并打包。脚本**每次都会**运行 `packaging/build-engine.sh` 构建或校验 Swift MLX
  本地转写 helper `pcm2text`（arm64 / macOS 14.0）：由 `engine/build-helper.sh` 从固定版本
  `mlx-swift` 0.33.1、`mlx-audio-swift` v0.2.2（`engine/Package.resolved` +
  `--force-resolved-versions`）与官方预编译 `Cmlx.xcframework`（0.33.1，固定 SHA-256）构建，
  不调用 `xcrun metal`、不需要 CMake；输出 `dist/r4/pcm2text` 与固定两个 sidecar
  `dist/r4/pcm2text-libs/Cmlx.framework`（arm64 瘦身）与
  `dist/r4/pcm2text-libs/libswiftCompatibilitySpan.dylib`。sidecar 集合是封闭的：缺任一、
  多出其它条目或旧后端模式标记一律 fail-closed。**构建不会下载模型权重**；用户按需
  下载的 5 档 `mlx-community` MLX safetensors 模型（约 0.57–2.47 GB）不随仓库或安装包分发。

**打包顺序固定**：先 `build-driver.sh`，再 `build-installer.sh`；`build-installer.sh`
末尾会自动跑 `verify-r4.sh --require-deployable`。不要反过来，也不要在构建前先跑
`verify-r4.sh` 判断旧 `dist/`——旧产物本来就不属于当前产品名。

## 发布资产（GitHub Actions → Draft Release）

`packaging/ci/release-assets.sh` 把通过 `verify-r4.sh --require-deployable` 的 `dist/`
与根许可材料、固定 tag 的源码归档、`SOURCE-SHA.txt`、`RELEASE-INFO.txt`、
`RELEASE-NOTES.md` 与 `SHA256SUMS.txt` 一起 staging 到精确集合，并在上传前后执行
`verify` 校验；`packaging/ci/release-notes-template.md` 定义 Release 正文中的未签名、
未公证、Gatekeeper、许可与非真机验证披露。资产只由 `release-build.yml` 构建并由
`release-upload.yml` 写入 Draft；不要手工把本机 `dist/` 上传成 Release。完整维护者
步骤与发布前检查清单见 [../docs/RELEASING.md](../docs/RELEASING.md)。

打包产物名统一来自 `packaging/product.env`：

```bash
APP_NAME="D3200 Bridge.app"
APP_DISPLAY_NAME="D3200 Bridge"
APP_BUNDLE_ID="io.github.lionelsy.d3200bridge"
INSTALLER_NAME="D3200Bridge-Installer.pkg"

DRIVER_NAME="D3200Mic.driver"
DRIVER_EXECUTABLE="D3200Mic"
DRIVER_BUNDLE_ID="io.github.lionelsy.d3200mic.driver"
DRIVER_CFBUNDLE_NAME="D3200 Mic"        # 驱动 bundle 的内部名，不是虚拟麦克风显示名
DRIVER_PKG_NAME="D3200Mic-Driver.pkg"

DEVICE_NAME="soundcore Work"            # 虚拟麦克风显示名 = 蓝牙设备名
DRIVER_DISPLAY_NAME="$DEVICE_NAME"

LEGACY_DRIVER_NAME_A="soundcoreWork.driver"
LEGACY_DRIVER_ID_A="com.soundcore.work.driver"
LEGACY_DRIVER_NAME_B="AnkerMic.driver"
LEGACY_DRIVER_ID_B="com.anker.ankermic.driver"
NOTES_NAME="INSTALL-NOTES.txt"
```

`dist/r4/`、`uninstall.sh`、`build-manifest.txt`、`SHA256SUMS` 是固定结构名，不在
`product.env` 里。App bundle 自身的名字仍由 Xcode 配置决定：`PRODUCT_NAME` 在
`soundcore-manager/macos/Runner/Configs/AppInfo.xcconfig`，`CFBundleDisplayName` 在
`soundcore-manager/macos/Runner/Info.plist`。`build-installer.sh` 会校验 staged App 的
`CFBundleIdentifier` / `CFBundleName` 与 `APP_BUNDLE_ID` / `APP_DISPLAY_NAME` 一致，
不一致直接失败。改 App/安装包名时必须同步修改这三处，并检查 `install-notes.txt`。

Release App 的默认路径是
`soundcore-manager/build/macos/Build/Products/Release/D3200 Bridge.app`，可用 `APP_SRC`
覆盖；驱动可用 `DRIVER_SRC` 覆盖。`APP_SRC` 与 `--build-app` 互斥；用 `DRIVER_SRC`
指定的驱动不会更新 `dist/r4`。`build-installer.sh` 在打包前会读取驱动的
`CFBundleIdentifier` / `CFBundleName` / `CFBundleExecutable`，与 `product.env` 不一致
（例如指向旧驱动）就直接拒绝，不会把旧身份装进新包。

版本号从 `soundcore-manager/pubspec.yaml` 读取，`VERSION=` 仍可覆盖；读不到就直接失败，
不会回退到虚构版本。

**版本锁步**：App（AOT 里的 parent-pid 绑定）、helper（`--parent-pid`）、显式
`Release.entitlements`、顶层 `dist/D3200Mic-Driver.pkg` 与一键包里的驱动二进制必须来自
同一次构建。`build-installer.sh` 末尾会自动跑 `verify-r4.sh --require-deployable`；失败
时删除 `dist/build-manifest.txt` 与 `dist/SHA256SUMS`，这份 dist 就不能安装。

## 产物

| 文件 | 说明 |
|---|---|
| `D3200 Bridge.app` | Release App（arm64；内嵌 arm64 桥接 `pcm2blackhole`、`pcm2text` 与 `pcm2text-libs/` 两个 sidecar） |
| `D3200Bridge-Installer.pkg` | **一键安装**：虚拟声卡驱动 + App（arm64-only、macOS 14.0+，未签名/未公证） |
| `D3200Mic-Driver.pkg` | 只安装/修复虚拟声卡驱动（arm64-only、macOS 14.0+） |
| `INSTALL-NOTES.txt` | 给最终用户的说明（源自 `packaging/install-notes.txt`） |
| `uninstall.sh` | 卸载脚本（逐字节复制 `packaging/uninstall.sh`） |
| `build-manifest.txt` | 构建指纹：`built_at`、`driver_sha256`、`driver_source`、`app_aot_marker`、`app_name`、`pcm2text_sha256`、`pcm2text_source=mlx-swift`、`pcm2text_mlx=mlx-swift 0.33.1 / mlx-audio-swift v0.2.2`（不含已移除的 `pcm2text_backend_mode`）。只有构建自检与 `--require-deployable` 都通过后才保留 |
| `SHA256SUMS` | `checksums.sh write` 生成：覆盖 installer、驱动 pkg、安装说明、`uninstall.sh` 与存在的 `build-manifest.txt`；不包含自身或目录 |
| `r4/D3200Mic.driver` | 驱动 bundle（arm64-only、macOS 14.0+），含 `Contents/Resources/LICENSE` 与 `NOTICE` |
| `r4/pcm2text` | 本地转写 helper（Swift MLX，arm64-only、macOS 14.0+） |
| `r4/pcm2text-libs/` | 固定两个 arm64-only sidecar：`Cmlx.framework`（arm64 瘦身）与 `libswiftCompatibilitySpan.dylib`（`lipo -thin arm64`） |
| `r4/D3200Mic-Driver.pkg` | 驱动包（与顶层同名包内容等价） |
| `LICENSE` / `NOTICE` / `THIRD-PARTY.md` / `LICENSES/` | 构建时随 App 与 dist 一起分发（在签名前写入） |

`dist/archive/<YYYYmmdd-HHMMSS>/` 是构建前隔离的旧产物。这些包**不要双击**，只作存档。

## 脚本做了什么

1. `build-driver.sh`：先归档 `dist/` 里上一代产品名的驱动、App 与安装包（按文件名匹配，
   不看显示名）；再从 `blackhole-src/` 用 `xcodebuild` 构建 arm64-only、macOS 14.0 的驱动，
   改名 bundle 与内部可执行文件、写 plist、复制 GPL `LICENSE` 和修改声明 `NOTICE`、
   ad-hoc 重签、校验架构（只有 `arm64`）、minos（14.0）与名称，最后 `pkgbuild` 出驱动包。
2. `build-installer.sh`：预检驱动身份（bundle ID / `CFBundleName` / 可执行文件名）；
   按需构建 App（仅 `--build-app`），并检查 AOT 镜像是否含 `helper args parent-pid` 与
   `--parent-pid` 标记；旧 App 会被拒绝。随后每次运行 `packaging/build-engine.sh`，
   并校验 `pcm2text` 与 `pcm2text-libs/` 固定两个 sidecar 契约（fail-closed）。
3. 用 `swiftc -O -swift-version 5 -target arm64-apple-macos14.0` 编译 arm64 的 `pcm2blackhole`。
4. 把桥接放进 `App/Contents/Resources/pcm2blackhole`，把 `pcm2text` 与
   `pcm2text-libs/{Cmlx.framework,libswiftCompatibilitySpan.dylib}` 放进
   `App/Contents/Resources/`，先对 helper 与每个 sidecar 做 ad-hoc 签名，再用显式
   `Release.entitlements` 重签 App，并断言无 `get-task-allow`、helper 含 `--parent-pid`、
   驱动相关字符串为 `soundcore Work` / `io.github.lionelsy.d3200mic.driver`、
   `pcm2text` 为 arm64-only / minos 14.0 / 单一 `@executable_path/pcm2text-libs` rpath /
   两个 sidecar 均 arm64-only / 依赖仅系统库与两个 sidecar / 无构建机 STAB 路径 / 无 XKCP 符号、`pcm2text_sha256` 与 `pcm2text_source` /
   `pcm2text_mlx` 写入 manifest。
5. 把驱动打成一键包里的驱动组件：`preinstall` 按文件名 + bundle ID 清理两个历史遗留
   驱动（ID 不符、symlink、不可读一律失败退出，绝不误删），`postinstall` 用
   `/usr/bin/killall coreaudiod` 重载 CoreAudio（macOS 没有 `/bin/killall`）；再用
   `productbuild` 合成单个安装包。
6. 把 `packaging/uninstall.sh` 复制到 `dist/uninstall.sh`，复制安装说明，并在签名前把
   仓库根的 `LICENSE` / `NOTICE` / `THIRD-PARTY.md` / `LICENSES/` 放进 App 与 dist。
7. 在 manifest 定稿之后、`verify-r4 --require-deployable` 之前运行
   `packaging/checksums.sh write dist` 写 `dist/SHA256SUMS`；写入失败会删除 manifest 与
   SHA256SUMS，避免“pkg 已换而 SHA 仍旧”。
8. 最后自检一键包：`pkgutil --expand-full` 出 `driver.pkg` / `app.pkg`，逐个用 `lsbom`
   和二进制 `cmp` 检查：驱动 payload 必须含 `HAL/D3200Mic.driver`，不得含两个历史驱动
   或 `BlackHole2ch`；App payload 必须含
   `D3200 Bridge.app/Contents/Resources/pcm2blackhole`；顶层驱动包与一键包里的驱动
   二进制必须逐字节一致。任一不符就删掉半成品并非零退出。

驱动源码在 `blackhole-src/`；`packaging/driver/` 只是旧驱动存档，已弃用（见
`packaging/driver/DEPRECATED.md`），打包不再引用。

## 校验

```bash
./packaging/verify-license.sh                  # 许可、声明与公开身份一致性（不需要 .git）
./packaging/verify-r4.sh                       # 静态档：只读检查，缺产物记 SKIP
./packaging/verify-r4.sh --require-artifacts   # 验收档：dist/r4 驱动产物缺失记 FAIL
./packaging/verify-r4.sh --check-present       # 门禁档：存在的 dist 产物必须干净
./packaging/verify-r4.sh --require-deployable  # 安装前必跑：整份 dist 可部署
```

`verify-r4.sh` 只读检查，不安装、不 sudo、不跑 Flutter。四档的区别：

- **static**：脚本/源码/驱动常量检查（含 `product.env` 身份常量）；缺可选产物只 skip，
  绿色不代表可以安装。
- **`--require-artifacts`**：在 static 之上要求 `dist/r4` 驱动 bundle 与 pkg 存在。
- **`--check-present`**：不要求产物存在，但一旦存在，就必须通过
  `--require-deployable` 的对应检查。
- **`--require-deployable`**：App 主可执行文件、`App.framework` AOT 与
  `FlutterMacOS.framework` 必须包含 arm64 slice；App 的 AOT 必须含 `helper args parent-pid`、
  内嵌 helper 必须含 `--parent-pid`、entitlements 不得含 `get-task-allow`；bridge、驱动与
  `pcm2text` 必须 arm64-only（`lipo -archs` 恰为 `arm64`，拒绝 `x86_64`）且 minos 14.0；
  `pcm2text` 与两个 sidecar 均须 arm64-only；`pcm2text` 的 `LC_RPATH` 只能是
  `@executable_path/pcm2text-libs`、依赖只能是系统库与 `Cmlx.framework/Versions/A/Cmlx` /
  `libswiftCompatibilitySpan.dylib`、符号表不得含构建机绝对路径或
  XKCP / Keccak / Kangaroo / FIPS202；App payload 必须含 `pcm2text-libs/` 两个 sidecar；
  安装包展开后的 Distribution 必须含 `hostArchitectures="arm64"` 且不含 `x86_64`、并声明
  `<os-version min="14.0"/>`；`dist/uninstall.sh` 必须存在且与源码逐字节一致；顶层驱动包
  与一键包必须使用同一驱动二进制，并与 `dist/build-manifest.txt` 的 `driver_sha256` 一致；
  manifest 必须含 `pcm2text_sha256`、`pcm2text_source=mlx-swift`、
  `pcm2text_mlx=mlx-swift 0.33.1 / mlx-audio-swift v0.2.2` 且不得有 `pcm2text_backend_mode`；
  `dist/SHA256SUMS` 必须完整且 `shasum -a 256 -c` 全 OK。

`build-installer.sh` 末尾会自动跑同一条 `--require-deployable`；失败时删除 manifest 与
SHA256SUMS 并以非零退出。

脚本读取 `Info.plist`（`verify-r4.sh`、`build-installer.sh`、`build-driver.sh`、
`embed-debug-helper.sh`、`uninstall.sh`、`verify-input-mute.sh`）时只以 `plutil -extract` 的
**退出状态**判定取值是否可读：macOS 14 / 15 的 `plutil` 在键缺失时把错误文本写到
**stdout**（较新系统写到 stderr），`$(plutil … || true)` 会把这段文本当成取值。读取失败一律
按空串处理；`packaging/tests/engine-helper-test.sh` 用把错误打到 stdout 的假 `plutil` 覆盖
这一行为，并禁止脚本里再出现 `plutil -extract … || true`。

`packaging/tests/` 是不构建、不安装的脚本级测试：

```bash
./packaging/tests/app-src-resolution-test.sh   # APP_SRC 解析与 --build-app 互斥
./packaging/tests/checksum-manifest-test.sh    # SHA256SUMS 与归档逻辑
./packaging/tests/embedded-helper-test.sh      # 内嵌 helper 标记（没有 Debug App 时 SKIP）
./packaging/tests/driver-identity-test.sh      # preinstall 的驱动身份/误删防护
./packaging/tests/engine-helper-test.sh        # pcm2text Swift MLX helper、pcm2text-libs 两个 sidecar 与 verify-r4 fail-closed 契约
```

另外 `packaging/verify-offline.sh` 是不依赖硬件/驱动的离线门禁：第一个阶段就是
`verify-license.sh`，随后是 `engine/tests/run.sh`、静态分析、全量 Flutter 测试、临时
`TMPDIR`/`HOME` 隔离、debug 构建与 native RunnerTests。它不安装任何东西。

`packaging/verify-input-mute.sh` 是驱动输入不受输出静音影响的验证脚本：默认需要真实
设备；`--source-only` 只做静态检查，可在没有录音豆时运行。

## 安装（新 Mac）

1. **先退出菜单栏里的旧 App**（否则旧桥接仍指向旧设备，安装后反复
   `device not found`）。
2. 双击 `D3200Bridge-Installer.pkg`（右键 → 打开），或按
   `packaging/install-notes.txt` 里给最终用户的终端命令执行；安装需要管理员密码。
3. 装完重新打开 `/Applications/D3200 Bridge.app`，允许蓝牙/麦克风，系统输入选
   `soundcore Work`，Typeless 选 `Auto-detect (soundcore Work)`。

App 内置桥接，启动时自动拉起，不需要终端、`nc` 或 `start-bridge.sh`。
完整的首次配置与排障见 [../INSTALL.md](../INSTALL.md)，架构、术语与默认值见 [../docs/architecture.md](../docs/architecture.md)。

## 卸载

源码目录里可以直接运行：

```bash
sudo ./packaging/uninstall.sh            # 删除 D3200Mic.driver
sudo ./packaging/uninstall.sh --legacy   # 顺带删除两个历史驱动（按文件名 + ID 校验）
```

`dist/uninstall.sh` 在构建时由 `build-installer.sh` 从 `packaging/uninstall.sh` 复制，
内容逐字节一致。脚本先打印待删路径，要求输入 `yes`；每个 bundle 都必须
`CFBundleIdentifier` 匹配才会删，ID 不符、symlink、非目录一律跳过并告警。不会删除
`BlackHole2ch.driver`，也不会删除 `/Applications/D3200 Bridge.app`（需手动删），只有
真的删掉了东西才重载 CoreAudio。

## 虚拟声卡要不要重新编译？

**换机器不用。** `D3200Mic.driver` 是编译好的 arm64-only（macOS 14.0+）HAL 插件，用
`dist/D3200Mic-Driver.pkg` 安装即可。

只有以下情况需要重新编译：

- 想改驱动/设备显示名（`BlackHole.c` 里的 `kDriver_Name` 等常量）
- 想改声道数（`kNumber_Of_Channels`）
- BlackHole 上游更新且你想跟进

重新编译直接跑 `./packaging/build-driver.sh`；构建前提与步骤见 [../docs/install-from-source.md](../docs/install-from-source.md)。

## 签名与 Gatekeeper

App 与驱动是 ad-hoc 签名，安装包（pkg）未签名、未公证（没有 Developer ID）；pkg 与
App 首次打开都可能被 Gatekeeper 拦截：右键 pkg/App → 打开，或到「隐私与安全性」点
「仍要打开」。较新的 macOS 若右键菜单没有「打开」，只走「隐私与安全性 → 仍要打开」
这条路径，然后重新双击 pkg。

- 两个 pkg 的 `pkgutil --check-signature` 都是 `Status: no signature`；App 与驱动的
  `codesign -dv` 是 `Signature=adhoc`、`TeamIdentifier=not set`。
- 如果你自己构建出了完整 `dist/`，可在 `dist/` 里跑
  `shasum -a 256 -c SHA256SUMS`。仓库不跟踪 `dist/` 里的构建产物，干净 clone 上没有
  这个文件，该命令不能当作发布/下载校验。
- 本项目不配置 Apple Developer ID 签名或公证：Release 资产由 GitHub Actions 从冻结
  tag/SHA 构建、先上传 Draft 再由维护者人工发布，App 与驱动保持 ad-hoc 签名，pkg 保持
  未签名、未公证；不要将产物描述为已签名或已公证，也不要建议关闭 SIP 或 Gatekeeper。

## 许可

根 `LICENSE` 已定稿：MIT（Copyright (c) 2026 Lionelsy，另含 Portions Copyright
(c) 2026 Rocky Shi），覆盖 `bridge/`、`packaging/`、`engine/`、`examples/`、仓库文档，以及
`soundcore-manager/` 中的本地修改与新增。

- **soundcore-manager/**：上游代码保持 MIT（Copyright (c) 2026 Rocky Shi，
  [../soundcore-manager/LICENSE](../soundcore-manager/LICENSE) 原样保留）；本地修改与新增的独立 MIT 声明见
  [../soundcore-manager/LICENSE.local](../soundcore-manager/LICENSE.local)，与根许可一致，不替换上游声明。
- **blackhole-src/**：可构建驱动的代码与构建文件（C 源码、plist、Xcode 工程及其
  workspace/scheme、BlackHoleTests、安装/卸载脚本）是 BlackHole 0.7.1 的修改版，按
  GPL-3.0-only 授权；全文见 [../blackhole-src/LICENSE](../blackhole-src/LICENSE)，修改声明见
  [../blackhole-src/NOTICE](../blackhole-src/NOTICE)。驱动 bundle 内同时携带
  GPL-3.0-only 全文 `Contents/Resources/LICENSE` 与本修改声明
  `Contents/Resources/NOTICE`。该目录中的上游文档与品牌素材不由本项目重新许可；
  `blackhole-src/README.md` 是本项目重写的驱动说明，按 MIT 授权。对外分发
  驱动二进制时，必须按 GPLv3 §6 在同一渠道提供对应源码或提供该条款允许的书面 offer，
  并指向固定 tag；同一 Release 随附固定 tag 源码归档、`LICENSE`、`NOTICE`、
  `THIRD-PARTY.md` 与 `LICENSES.tar.gz`，详见 `../THIRD-PARTY.md` 第 4 节。
- **第三方组件**：按 `../THIRD-PARTY.md` 与 `../LICENSES/` 中各自的许可授权。
  当前依赖树中的全部软件依赖均采用 OSI 认可的开源许可，不含自定义许可、非商业许可或来源许可限制的组件
  （包含 `engine/Package.resolved` 固定的 SwiftPM 依赖与官方预编译 `Cmlx.xcframework`
  内组件；`swift-crypto` 内 vendored 的 XKCP 为 CC0 / 公有领域，未被链接进 helper）。
  用户按需下载的 5 档 `mlx-community` MLX safetensors 模型权重（Apache-2.0 / MIT）不进入
  仓库、不随安装包分发，也不计入依赖树。
- **图片与品牌素材**：App 图标、App 内产品图、驱动图标与 `blackhole-src/Images` 中的
  图片呈现的是 Anker/soundcore 产品（或 BlackHole/Apple 素材），权利归各自权利人，
  不在本项目的 MIT 或 GPL-3.0-only 授权范围内。

`build-installer.sh` 在签名前把根 `LICENSE` / `NOTICE` / `THIRD-PARTY.md` /
`LICENSES/` 写入 App 与 dist。以上是事实与许可范围说明，不构成法律意见；对外分发前
建议咨询律师。

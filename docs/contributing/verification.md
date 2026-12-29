# 验证门禁 / Verification gates

[文档索引 / Documentation index](../README.md) · [架构 / Architecture](../architecture.md) · [从源码构建 / Build from source](../install-from-source.md) · [安装与迁移 / Install and upgrade](../../INSTALL.md)

本文件规定哪类改动跑哪个门禁、什么才算绿、什么必须记为 blocked。除显式写了 `cd` 的步骤外，命令都在仓库根目录执行。事实以仓库当前内容为准。
This file defines which gate covers which change, what counts as green, and what must be recorded as blocked. Run commands from the repository root unless a `cd` is shown; the repository is the source of truth.

## 0. 结果口径 / Result vocabulary

| 结果 / Result | 含义 / Meaning |
|---|---|
| PASS | 本次会话实际执行且 exit 0；记录命令、被测提交与日期。Executed in this session, exit 0; record command, commit, date. |
| FAIL | 实际执行且 exit != 0。Executed, exit != 0. |
| BLOCKED | 环境不具备（无 GUI/WindowServer、无真机、无驱动、无网络），未执行；写明缺什么。Environment missing; state what is missing. |
| NOT RUN | 计划内未执行且没有阻塞理由。Not executed with no blocking reason. |

- 无 GUI 时记录 BLOCKED，不能记绿。Without a GUI session record BLOCKED — never green.
- 未实际执行的检查不能写成“已验证 / 通过”；禁止跳过用例、放宽断言或伪造输出。A check that was not executed is never "verified"; do not skip cases, relax assertions or fabricate output.
- 门禁结果绑定被测树：先记录 `git rev-parse HEAD` 与 `git status --porcelain` 摘要。A gate result is bound to the tree under test.

## 1. 自动 CI / Automatic CI gates

配置：`.github/workflows/ci.yml`（`permissions: contents: read`，action 固定到完整 commit SHA，无签名身份、无 secrets、无 GUI-only 测试）。四个自动 job（`hygiene`、`flutter`、`app-build`、`native`）与一个路径检测 job：

### `hygiene` job（`ubuntu-24.04`，约 15 s）

```bash
bash packaging/verify.sh --require-shellcheck
```

静态模式（macOS / Ubuntu 均可，<5 s）只读检查：许可与声明文件、`blackhole-src/` 的 GPL-3.0-only 边界、`LICENSES/SHA256SUMS` 完整性；`LICENSES/pub-dependencies.tsv` 覆盖 `soundcore-manager/pubspec.lock` 全部包且许可族属于 OSI 白名单；公开树卫生（私有路径、绝对主目录路径、真实邮箱/凭据、模型权重、>1 MiB 文件与 `packaging/hygiene-allowlist.txt`）；`lib/l10n/` 外无新增中文字面量与 `app_en.arb` 引号/CJK 规则；`killall coreaudiod` 仅允许位于 `build-installer.sh` postinstall、`uninstall.sh`、`driver-scripts/` 与文档；`packaging/product.env`、`pubspec.yaml`、`Info.plist`、`AppInfo.xcconfig` 与 `BlackHole.c` 的产品身份/版本同步；`shellcheck -S warning packaging/*.sh packaging/ci/*.sh packaging/driver-scripts/preinstall packaging/driver-scripts/postinstall`（`--require-shellcheck` 时缺失即失败）。`hygiene` job 会先确保 shellcheck 已安装。

### `changes` job（`ubuntu-24.04`）

用 `git diff --name-only --no-renames`（单提交分支回退用 `git ls-tree -r --name-only`）检测改动路径并输出 `flutter` / `native` / `app` 布尔值；不依赖外部 paths-filter action：

- `flutter`：push 改到 `soundcore-manager/**` 或 `.github/workflows/ci.yml`，或任意 `pull_request`，或 `workflow_dispatch`。
- `native`：改到 `bridge/**`、`engine/**`、`blackhole-src/**`、`packaging/build-*.sh`、`packaging/ci/check-helper-arch.sh` 或 `.github/workflows/ci.yml`，或 `workflow_dispatch`。
- `app`：改到 `soundcore-manager/macos/**` 或 `.github/workflows/ci.yml`，或 `workflow_dispatch`；纯 Dart 改动不触发，`app-build` 因路径过滤不运行时该 job 为 `skipped`。

### `flutter` job（`macos-26`，按路径/PR/手动触发）

Flutter 固定 3.50.0；运行：

```bash
cd soundcore-manager && flutter pub get --enforce-lockfile
# flutter gen-l10n 前后比较 lib/l10n/generated 全文件 SHA-256，并断言该目录无未提交改动
cd soundcore-manager && flutter analyze
cd soundcore-manager && flutter test --concurrency=3   # TMPDIR 为独立目录，并断言未写共享 AnkerRecorder
```

它证明 l10n 生成物与 ARB 同步、Dart analyze 与全量测试（含源码卫生与英文布局）通过；Dart job 本身不跑 `flutter build macos --debug`、桥接或 `pcm2text` 构建，macOS 原生壳改由 `app-build` 编译。

### `app-build` job（`macOS app compile`，`macos-26`，按路径/手动触发）

当 `soundcore-manager/macos/**` 或 `.github/workflows/ci.yml` 改动时在 push、pull request 与 `workflow_dispatch` 上运行：

```bash
cd soundcore-manager && flutter pub get --enforce-lockfile
cd soundcore-manager && FLUTTER_XCODE_CODE_SIGNING_ALLOWED=NO flutter build macos --debug --no-pub
cd soundcore-manager && xcodebuild build-for-testing \
  -workspace macos/Runner.xcworkspace \
  -scheme Runner \
  -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$PWD/build/macos" \
  OBJROOT="$PWD/build/macos/Build/Intermediates.noindex" \
  SYMROOT="$PWD/build/macos/Build/Products" \
  COMPILER_INDEX_STORE_ENABLE=NO \
  CODE_SIGNING_ALLOWED=NO
# 断言 Debug App 与 RunnerTests.xctest 的可执行文件存在
```

它只证明 macOS 原生壳与测试包在未签名配置下能编译通过：不执行任何 XCTest（菜单栏等 XCTest 需要 GUI 会话，`RunnerTests` 只被编译、不运行），不配置签名身份、keychain 或 secrets，新 runner 首次运行需要网络下载 Flutter artifacts、pub 依赖与 CocoaPods。`app-build` job（`macOS app compile`）与 release 工作流的 `ci-gate` 门禁都尚未在 GitHub runner 上实际运行：编译命令只在本地执行过（未执行 XCTest），门禁脚本只用假 `gh` 夹具测试过。

### `native` job（`macos-26`，按路径/手动触发）

所有步骤使用编号 `macos-26` 镜像默认 Xcode 26.6；开头以只读 guard 校验 Xcode ≥ 26.4 / Swift ≥ 6.3（Swift MLX 包要求 Swift tools 6.3）：

```bash
# bridge: swiftc -O -swift-version 5 -target arm64-apple-macos14.0（arm64/minos 14.0/标记断言）
"$RUNNER_TEMP/pcm2blackhole" --self-test
for t in bridge/tests/run-*.sh; do bash "$t"; done
bash engine/tests/run.sh
bash packaging/build-engine.sh   # actions/cache 恢复 ~/Library/Caches/org.swift.swiftpm 与 engine/.build/Cmlx.xcframework.zip
bash packaging/ci/check-helper-arch.sh dist/r4/pcm2text
# dist/r4/pcm2text --help、--parent-pid、未知模型类型冒烟、二进制与源码 marker 断言
bash blackhole-src/BlackHoleTests/run-host-tests.sh
```

`build-engine.sh` 构建 Swift MLX `pcm2text`（arm64 / macOS 14.0，固定 `mlx-swift` 0.33.1 / `mlx-audio-swift` v0.2.2 与官方预编译 `Cmlx.xcframework`，无 CMake、无 Metal toolchain），`cmp` 核对 `LICENSES/` 中 vendored NOTICE/ACKNOWLEDGMENTS 与固定检出逐字节一致；helper 检查覆盖架构/minos/rpath/依赖/无 XKCP 符号与生命周期标记。`engine/tests/run.sh` 同时运行 `engine/tests/build-helper-checkout-tests.sh`（检出精确校验、漂移时保留开发者目录并改用干净克隆镜像的离线用例）。

### 手工 Release 工作流（不进入自动 CI）

`.github/workflows/release.yml` 仅 `workflow_dispatch`，输入 `release_tag`（`vMAJOR.MINOR.PATCH`）与 `source_sha`（40 位小写十六进制）：

- `ci-gate`（`ubuntu-24.04`，`timeout-minutes: 10`，`permissions: contents: read` + `actions: read`）：校验输入格式并签出 `source_sha`，运行 `bash packaging/ci/verify-ci-runs.sh "$source_sha" ci.yml --require ...`，要求冻结提交上有一次 `completed` 且 `success` 的 `macOS CI` 运行，且四个必需 job（`static hygiene and licenses`、`flutter analyze and test`、`bridge, engine and driver tests` 与 `macOS app compile`）的结论全部为 `success`；被路径过滤 `skipped` 的 job 永不算通过，缺少任一 job 同样失败，失败时打印该运行与每个必需 job 的结论。只有 `push` 或手动 `workflow_dispatch` 触发的运行签出精确的冻结提交，`pull_request` 运行签出的是与 base 分支合并后的结果、永不算数；拿不到合格运行时，先在冻结 tag 上 `gh workflow run ci.yml --ref "$tag"` 手动 dispatch `macOS CI` 并等它成功。只读取 Actions 运行记录，不写资产。
- `build`（`macos-26`，`needs: ci-gate`，`permissions: contents: read`）：校验冻结 tag / `HEAD` / dispatch 提交 / `source_sha` 一致且短版本匹配 `pubspec.yaml`；运行 `bash packaging/verify.sh` 静态门禁；缓存 SwiftPM/Cmlx 后运行 `build-driver.sh`、`build-engine.sh`、`build-installer.sh --build-app`（含 Flutter Release 重编与嵌入），恢复 `soundcore-manager/macos/Podfile.lock`；运行 `bash packaging/verify.sh --deployable` 与 `packaging/ci/release-assets.sh stage/verify`；上传 `release-candidate` artifact。
- `upload-draft`（`ubuntu-24.04`，`needs: build`，`permissions: contents: write`）：重新校验 `SHA256SUMS.txt`、`SOURCE-SHA.txt` 与 `release-assets.sh verify`；若该 tag 没有 Release 则用 `gh release create --draft` 创建 Draft；若已有 Draft 则更新正文并 `--clobber` 上传 14 个资产；若 tag 已有非 Draft 的已发布 Release 则 fail-closed；上传后复读校验并写 `release-upload-receipt`。**绝不调用 Publish**，人工复核后在 GitHub 手动发布。

流程与检查清单见 [docs/RELEASING.md](../RELEASING.md)。`app-build` job（`macOS app compile`）与 `ci-gate` 门禁尚未在 GitHub runner 上实际运行：编译命令只在本地执行过（未执行 XCTest），`verify-ci-runs.sh` 只用假 `gh` 夹具测试过；本地测试通过不等于 GitHub Actions 已实跑。

## 2. 手动确定性门禁 / Manual deterministic gates

```bash
bash packaging/verify.sh                     # 静态模式（许可/卫生/身份/可选 shellcheck）
bash packaging/verify.sh --require-shellcheck  # 本机或 CI 强制要求 shellcheck
bash packaging/verify.sh --deployable        # 对已有 dist/ 做完整可部署验收（macOS；安装前必跑）
bash packaging/verify.sh --driver-scripts <展开的绝对路径组件目录> [label]  # 只检查解包后的驱动安装脚本（macOS）
bash packaging/embed-debug-helper.sh         # 重嵌 Debug helper 并校验
bash packaging/embed-debug-helper.sh --check
bash engine/tests/run.sh
for t in bridge/tests/run-*.sh; do bash "$t"; done
bash blackhole-src/BlackHoleTests/run-host-tests.sh
```

`packaging/verify.sh --deployable` 校验 `dist/D3200Bridge-Installer.pkg`、`dist/D3200Mic-Driver.pkg`、`dist/r4/` 驱动、Release App 的 bundle ID/版本/entitlements（含 `network.server` 与 `device.audio-input`、无 `get-task-allow`）、主可执行文件、`App.framework` AOT 与 `FlutterMacOS.framework` 的架构、内嵌桥接与 `pcm2text`（arm64-only / minos 14.0 / `check-helper-arch.sh` / 标记 / sidecar 集合与无 XKCP 字符串）、驱动身份与资源、manifest 字段、`SHA256SUMS`、`uninstall.sh` / `INSTALL-NOTES.txt` 一致性，以及安装包 Distribution 只写新身份（`io.github.lionelsy.d3200mic.driver` / `io.github.lionelsy.d3200bridge`）、仅 arm64 与 macOS 14.0。三种模式均只读：不安装、不用 `sudo`、不触碰 HAL、不启动 helper 或 App。

`--deployable` 还对独立驱动包与一键包内嵌的 `driver.pkg` 复用同一解包脚本检查：`PackageInfo` 必须挂载 `./preinstall` 与 `./postinstall`，`Scripts/` 不能是符号链接，`Scripts/preinstall` 与 `Scripts/postinstall` 必须是普通可执行文件、权限位与仓库源一致且与 `packaging/driver-scripts/preinstall`、`packaging/driver-scripts/postinstall` 逐字节相同（只检查，从不执行）；旧的 `dist/` 里脚本过期时这里会失败，需重编安装包。第三种模式 `--driver-scripts <展开的绝对路径组件目录> [label]`（仅 macOS，需要 `stat` / `grep` / `cmp`）对单个已解包组件目录运行同一检查，默认 label 为 `driver-scripts`，用法错误、目录非绝对路径或 Linux 上缺工具时退出 2，结果同样以 `verify: N ok, M failed` 与 `RESULT: PASS|FAIL` 输出。

驱动包的 `preinstall` 是两阶段、fail-closed 且可回滚的清理：第一阶段在改动任何东西之前校验架构（arm64）、macOS ≥ 14、`HAL_DIR`（绝对路径、非符号链接、可读；目录不存在时直接以 0 退出）以及三个固定路径——已安装的 `D3200Mic.driver` 必须带 `io.github.lionelsy.d3200mic.driver`，两个历史遗留只按精确文件名 + bundle ID（`soundcoreWork.driver` / `com.soundcore.work.driver`、`AnkerMic.driver` / `com.anker.ankermic.driver`）识别，symlink、非 bundle、`Info.plist` 不可读或 ID 不符、遗留 bundle 旁残留 `.d3200bridge-removing` 暂存项都会在改动任何东西之前拒绝安装；全部通过后才把遗留 bundle 用同目录原子 rename 暂存，在第一次删除前预检暂存树没有 `uchg` / `schg` 不可变标志且目录对所有者可写，然后才逐个 `/bin/rm -R`，任一移动、预检或删除失败都会把已暂存目录移回原处并以非零退出，只有真正删除成功的 bundle 输出 `removed legacy`。`postinstall` 在安装后执行 `/usr/bin/killall coreaudiod` 重载 CoreAudio（失败只告警，仍以 0 退出）。

调试构建本身不重嵌 helper；需与当前 `bridge/` 同步时运行 `embed-debug-helper.sh`，它只修改 Debug App（不碰 `dist/`、Release、`/Applications` 或运行中的 App），以 ad-hoc 无 entitlements 签名 helper，并用 `DebugProfile.entitlements` 重签 App。`check-embedded-helper.sh <app> <helper>` 校验嵌入结果。`packaging/build-engine.sh` 负责把 Swift MLX `pcm2text` 构建到 `dist/r4/`，不下载模型权重、不安装、不提权。

## 3. GUI 门禁 / GUI gates

- native RunnerTests（`xcodebuild test ... -only-testing:RunnerTests`）需要登录的 macOS GUI 会话；不进入 CI，只能在真机手动运行并记录结果。先执行一次 `flutter build macos --debug`（`pod install`），再用隔离的 `HOME` 运行：

```bash
RUNNER_HOME="$(mktemp -d)"
mkdir -p "$RUNNER_HOME"
(cd soundcore-manager && env HOME="$RUNNER_HOME" CFFIXED_USER_HOME="$RUNNER_HOME" \
  xcodebuild test -quiet \
  -workspace macos/Runner.xcworkspace \
  -scheme Runner \
  -configuration Debug \
  -destination 'platform=macOS' \
  -only-testing:RunnerTests)
```

  app-hosted 测试包会启动真实 App，因此必须把 `HOME` / `CFFIXED_USER_HOME` 指向一次性目录，避免读写开发者真实容器；RunnerTests 应至少 400 条执行且全部通过、0 失败/跳过。
- 应用内语言切换、原生主菜单、权限弹窗与菜单栏交互需要真实窗口会话；真机界面验收前不得记为已验证。

## 4. 硬件门禁 / Hardware gates

无真机时一律 BLOCKED。真机依赖项：BLE 配对/连接/电量与设备按键录音、设备端自动删除、Wi-Fi 导出/热点与续传、驱动安装/重载与 CoreAudio 实际输出、Typeless 实际输入、应用内提醒 / 主窗口横幅、回读监听空闲休眠唤醒、真实权重模型下载与沙箱内推理、真实 D3200 音频转写质量/速度/内存、macOS 14/15 实机运行、30 分钟 soak。离线测试与 CI 通过不等于这些项目已验证。

部署机 soak、看门狗人工验收与回滚步骤见 [packaging/README.md](../../packaging/README.md#部署机验收soak-与回滚) 与 [bridge/README.md](../../bridge/README.md#自测不接录音豆)。soak 只有 `RESULT: ACCEPTED` 才算验收；`--force` 或短时运行只是 bench/smoke。

## 5. 记录模板 / Record template

```text
Date:
Commit / tree:
Command:
Result: PASS | FAIL | BLOCKED | NOT RUN
Evidence: (exit code, summary counts, artifact path or reason blocked)
```

不要用跳过用例、删除断言、放宽匹配或伪造输出让门禁变绿；发现基线抖动先记录复现条件，再修复测试或代码。

# 验证门禁 / Verification gates

[文档索引 / Documentation index](../README.md) · [架构 / Architecture](../architecture.md) · [从源码构建 / Build from source](../install-from-source.md) · [升级与迁移 / Upgrade and migration](../migrate-from-preview.md)

本文件规定：哪类改动该跑哪个门禁、什么才算绿、什么必须记为 blocked。
This file defines which gate covers which change, what counts as green, and
what must be recorded as blocked.

除显式写了 `cd` 的步骤外，所有命令都在仓库根目录执行。版本、端口、路径与系统要求的
依据行号写在括号里；事实以仓库当前内容为准。
Run every command from the repository root unless a `cd` is shown. The file
and line cited in parentheses is the source of each version, port, path and
system requirement.

## 0. 结果口径 / Result vocabulary

| 结果 / Result | 含义 / Meaning |
|---|---|
| PASS | 该命令在本次会话中实际执行，exit 0；记录命令、被测的树/提交与日期。Executed in this session, exit 0; the command, tree/commit and date are recorded. |
| FAIL | 实际执行，exit != 0。Executed, exit != 0. |
| BLOCKED | 环境不具备（无 GUI/WindowServer、无真机、无驱动、无网络），没执行或执行到前置条件就停；必须写明缺什么。Environment missing; state exactly what is missing. |
| NOT RUN | 计划内未执行，且没有可写的阻塞理由。Not executed and no blocking reason. |

- **无 GUI 时记录 blocked，不记绿。**
  **Without a GUI session, record BLOCKED — never green.**
- 没有实际执行过的检查不能写成「已验证 / 通过」；不能用跳过用例、放宽断言或伪造输出来凑绿。
  A check that was not actually executed is never written as "verified" or
  "passing"; do not skip cases, relax assertions or fabricate output to get green.
- 门禁结果绑定被测的树：先记 `git rev-parse HEAD` 与 `git status --porcelain` 的摘要，再跑命令。
  A gate result is bound to the tree under test: record `git rev-parse HEAD`
  and the `git status --porcelain` summary before running it.

## 1. CI 门禁（自动）/ CI gates (automatic)

配置文件：`.github/workflows/ci.yml`。

- runner 为编号 `macos-26`（arm64；镜像默认 Xcode 26.6，Swift ≥ 6.3）；所有步骤（含 Flutter）
  都使用该默认 Xcode，不设置 `DEVELOPER_DIR`、不调用 `xcode-select`。Swift MLX helper 的构建与
  离线测试步骤在开头以只读 toolchain guard 要求 Xcode `>= 26.4` 且 Swift `>= 6.3`
  （`engine/Package.swift` 使用 `swift-tools-version: 6.3`；Swift 6.3 自 Xcode 26.4 起提供，
  较旧的 `macos-15` 镜像最高只有 Xcode 26.3 / Swift 6.2.4，无法构建 helper）。Flutter `3.50.0`
  （[docs/install-from-source.md 的「前提」](../install-from-source.md#前提)；
  `pubspec.lock:806` 要求 Dart ≥ 3.13.0，`pubspec.lock:807` 要求 Flutter ≥ 3.47.0）。
- `permissions: contents: read`；`concurrency` 取消同 ref 的旧运行；job 级
  `timeout-minutes`（`macos` 60——v1.4.0 Run `51307652941` 在 `macos-26` 镜像上实测约 41 分钟，
  其中 `flutter test` 约 32 分钟：`macos-26` 是 3 核 runner，package:test 默认并发为
  `numberOfProcessors ~/ 2 = 1`，现在 `flutter test` 显式使用 `--concurrency=3`（见下），新耗时
  待下一次 CI 实跑记录；`offline-checks` 30，手工 `publish-snapshot` 120）。
- 不配置签名身份、不读任何凭据；debug 构建只有 ad-hoc 签名
  （`soundcore-manager/macos/Runner.xcodeproj/project.pbxproj:745,822,878` 的
  `CODE_SIGN_IDENTITY = "-"`）。打包脚本同样只用 ad-hoc：
  `packaging/build-driver.sh:418`（`CODE_SIGNING_ALLOWED=NO`）、
  `packaging/build-driver.sh:499`（`codesign --force --deep -s -`）、
  `packaging/build-installer.sh:456,958,978`（`codesign --force -s -`）。打包脚本还会继续
  改动，行号会移动；找不到时按括号里的标记检索。
- 触发：`push` 到 `main`、所有 `pull_request`、`workflow_dispatch`（含 `build_installer`
  布尔输入）。

CI 有两个并行 job：

### `macos`（analyze, test, debug build, bridge）

`macos` job 依次执行（与 workflow 文件一致）：

```bash
# 所有步骤（含 Flutter）使用 macos-26 镜像默认 Xcode 26.6；pcm2text helper 构建/离线测试步骤
# 在步骤开头运行只读 toolchain guard：断言 xcodebuild -version 为 Xcode >= 26.4、
# swift --version 为 Swift >= 6.3，不满足即失败
flutter --version
cd soundcore-manager && flutter pub get --enforce-lockfile
(cd soundcore-manager && flutter gen-l10n)
# 生成前后比对 soundcore-manager/lib/l10n/generated 全文件排序后的 shasum -a 256 清单；
# CI 另断言该目录在 git status --porcelain --untracked-files=all 中为空
cd soundcore-manager && flutter analyze
cd soundcore-manager && flutter test --concurrency=3   # TMPDIR 指向 runner.temp 下的独立临时目录，并断言未写共享 temp 根；3 核 runner 默认并发为 1
cd soundcore-manager && flutter build macos --debug
cd bridge && swiftc -O -swift-version 5 -target arm64-apple-macos14.0 \
  -o "$RUNNER_TEMP/pcm2blackhole" \
  main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift \
  -framework AVFoundation -framework CoreAudio
codesign --force -s - "$RUNNER_TEMP/pcm2blackhole"
# 断言 lipo -archs 精确为 arm64（出现 x86_64 即失败）且 vtool -show-build minos 14.0
strings -a "$RUNNER_TEMP/pcm2blackhole" | grep -F -- '--parent-pid'
strings -a "$RUNNER_TEMP/pcm2blackhole" | grep -F -- 'engine restart succeeded'
strings -a "$RUNNER_TEMP/pcm2blackhole" | grep -F -- '--monitor-idle-sleep'
"$RUNNER_TEMP/pcm2blackhole" --self-test
# 固定 SHA 的 actions/cache@v6.1.0 恢复 ~/Library/Caches/org.swift.swiftpm 与
# engine/.build/Cmlx.xcframework.zip（key 取 engine/Package.resolved 与 engine/build-helper.sh 的 hash）；
# build-helper.sh 仍按固定 SHA-256 校验 Cmlx 归档，缓存缺失或被篡改时重新下载
# pcm2text helper（Swift MLX，arm64 / macOS 14.0+；固定预编译 Cmlx；不调用 Metal toolchain）
# 该步骤在开头运行只读 Xcode/Swift 版本 guard（Xcode >= 26.4 / Swift >= 6.3）
bash packaging/build-engine.sh
cmp engine/.build/spm/checkouts/swift-asn1/NOTICE.txt LICENSES/swift-asn1-NOTICE.txt
cmp engine/.build/mlx-swift/ACKNOWLEDGMENTS.md LICENSES/mlx-swift-ACKNOWLEDGMENTS.txt
bash packaging/ci/check-helper-arch.sh dist/r4/pcm2text
# 架构、minos 14.0、rpath、依赖与无 XKCP 符号的检查见 check-helper-arch.sh 一节
dist/r4/pcm2text --help      # 断言含 X-D3200-Token / --token-stdin / --model <dir> / --max-seconds /
                             # /health / /inference / /v1/audio/transcriptions / 127.0.0.1；
                             # 并断言不再出现 --threads / --lib-dir
# 不支持 model_type 的冒烟：退出码 1，stderr 依次出现 pcm2text starting、
# pcm2text listening {"port":N}、pcm2text model-loading、
# pcm2text failed {"reason":"unsupported-model-type"}
# 已退出父进程的 --parent-pid 冒烟：退出码 0，stderr 出现 pcm2text starting 与 pcm2text parent-exit
# 源码生命周期标记（model-loaded / idle-exit / inference / inference-error / signal-exit / vad / ready）、
# 二进制标记（X-D3200-Token / unsupported-model-type / pcm2text - local transcription helper）与
# 禁止 token（PCM2TEXT_STUB_ / stub[ / transcribe.cpp / transcribe_abi / libtranscribe.dylib /
# libggml / silero_vad / prebuilt-dlopen）
```

这条 job 证明：生成的多语言代码与 `soundcore-manager/lib/l10n/*.arb` 同步
（`flutter gen-l10n` 前后 `lib/l10n/generated/` 全文件的排序 SHA-256 清单一致，且该目录
在 git status 中无未跟踪或未提交改动；`flutter test` 自身不会重新生成，生成文件必须入库）、Dart 代码通过 analyze 与全量单元/组件测试（含测试内 `git diff HEAD`
用例，checkout 提供 `.git`；以及 ARB 一致性、生成代码不含漏译中文、英文长度预算、
本地化源码卫生门禁与英文布局矩阵）、debug App 能编译、桥接能编出 arm64-only 且
minos 14.0 的 helper 并保留 `--parent-pid`、`engine restart succeeded` 与
`--monitor-idle-sleep` 三个标记（标记契约见 `packaging/verify-offline.sh` 的桥接标记阶段），
并通过离线 `--self-test`；同时证明 `pcm2text` 可由 `packaging/build-engine.sh` 构建为
arm64-only、macOS 14.0 的 Swift MLX helper（固定预编译 `Cmlx.framework`，无 Metal
toolchain），满足 rpath / 依赖 / 无 XKCP 符号契约，含必需协议与生命周期标记，不携带
离线 stub 或旧 transcribe.cpp / GGUF 实现痕迹，并对不支持模型类型与已退出父进程的
冒烟行为正确。

它**不**证明：原生 RunnerTests（含菜单栏本地化与 bundle 资源本地化用例）、Release
App/安装包/驱动、真实音频设备、BLE、自动删除、Typeless 转写。

### `offline-checks`（offline static checks）

不安装 Flutter、不需要 GUI、不构建驱动或安装包、不写任何密钥/凭据；依次执行：

```bash
status=0
bash packaging/verify-license.sh || status=1
bash packaging/verify-r4.sh || status=1                  # 静态模式；新 checkout 无 dist/，产物检查按 SKIP 处理
bash packaging/ci/check-deps-license.sh || status=1
bash packaging/ci/run-packaging-tests.sh || status=1     # packaging/tests/*.sh + packaging/ci/tests/run-*.sh
# CI 的 engine/tests/run.sh 步骤在开头以只读 guard 校验 Xcode >= 26.4 / Swift >= 6.3
bash engine/tests/run.sh || status=1                     # pcm2text 离线 Swift 测试（weight-free FakeBackend）
for t in bridge/tests/run-*.sh; do
  echo "==> $t"
  bash "$t" || status=1
done
bash blackhole-src/BlackHoleTests/run-host-tests.sh || status=1
command -v shellcheck >/dev/null 2>&1 || HOMEBREW_NO_AUTO_UPDATE=1 brew install shellcheck || status=1
bash packaging/ci/run-shellcheck.sh --require || status=1
exit "$status"                                           # 汇总所有步骤后如实失败
```

- 上面代码块是本地等效命令：任一步失败仍会继续执行其余步骤，最后以非零状态汇总退出；
  CI 中这些步骤分属独立 step，任一步失败即让 job 失败。
- `check-deps-license.sh`：`THIRD-PARTY.md` §5.1 表只校验 `soundcore-manager/pubspec.lock`
  的直接依赖（direct main / direct dev）集合与版本；`LICENSES/pub-dependencies.tsv` 的全部
  数据行对照 `pubspec.lock` 全部 packages（direct + transitive）逐行校验 name、version、
  kind（第 3 列 `direct`，值只能是 `direct`/`transitive`）、license 与 obligations（必填
  非空），缺失、重复、多余、版本漂移、分类错误或空字段都会失败；同时校验许可族白名单：
  对 TSV 第 4 列去掉括号注释后按 `+` 拆分，每一段必须属于允许的开源许可族，或整体为
  “聚合许可”，否则失败并输出 `license family not allowlisted: <name>: <license>`。
  原生依赖改为读 `engine/Package.resolved`（identity、version、revision、location）并用
  「包 → SPDX」映射表逐项校验远程包与本地包（如 `mlx-swift` 0.33.1、
  `mlx-audio-swift` v0.2.2 等），许可族白名单为 MIT、BSD-2-Clause、BSD-3-Clause、
  Apache-2.0、ISC；`LICENSES/native-dependencies.tsv` 按新的 SwiftPM 依赖表逐行校验
  （7 列格式同上）；脚本还断言最终 helper 符号表不含 XKCP（Keccak / Kangaroo / FIPS202）
  作为许可边界守护（`swift-crypto` 内 vendored 的 XKCP 声明为 CC0 / 公有领域、不在 OSI
  名单，且未被链接进 helper）。`LICENSES/` 下的独立许可文本检查脚本已映射的分组（Flutter
  SDK 的 flutter/flutter_test、flutter_opus + libopus、pointycastle，共 6 个文件），并不
  要求每个依赖都有独立许可文本；SwiftPM 与 `Cmlx.xcframework` 的许可文本由
  `verify-license.sh` 单独校验。
- 桥接离线运行器（`bridge/tests/run-*.sh`）与驱动宿主侧测试都只用临时目录与用户态
  编译器/ASan，不安装任何东西、不碰 `/Library/Audio/Plug-Ins/HAL`、不访问真实设备或网络。
- shellcheck 策略：`packaging/ci/run-shellcheck.sh` 在本机缺 shellcheck 时打印显式
  `SKIP` 并 exit 0，带 `--require` 时 exit 2；CI 缺工具时先用 Homebrew 安装，再以
  `--require` 运行（安装失败或工具仍缺席都会让 job 失败）。lint 范围是
  `packaging/ci/run-shellcheck.sh` 里的显式清单（含 `packaging/verify-license.sh` 与
  `packaging/tests/verify-license-coverage-test.sh`）加上 `packaging/ci/tests/run-*.sh`，参数为
  `--shell=bash --severity=warning`；不使用 `packaging/ci/*.sh` 通配。
- CI 耗时（GitHub Actions `macos-26` 实跑观测，v1.4.0 Run `51307652941`）：`macos` job 约
  41 分钟（`flutter test` 约 32 分钟、`flutter build macos --debug` 约 1 分 49 秒、Swift MLX
  `pcm2text` helper 构建与 arch/marker 检查约 5 分 11 秒）。3 核 runner 上 package:test 默认
  并发为 `numberOfProcessors ~/ 2 = 1`，因此 `flutter test` 原来完全串行；当前 `ci.yml` 已改为
  `flutter test --concurrency=3` 并为 SwiftPM 仓库缓存与 `Cmlx.xcframework.zip` 增加固定 SHA 的
  `actions/cache`（`build-helper.sh` 仍做 SHA-256 校验），新耗时尚未在 GitHub Actions 重新
  实跑，需在下次运行记录；该 job 的 `timeout-minutes` 仍为 60。`offline-checks` 与 `macos`
  并行，墙钟增量预计接近 0；其本地等效命令约 2–2.5 分钟，GitHub runner 耗时以实跑记录为准。

手工触发的 `publish-snapshot` job 只跑已提交的 HEAD 树，默认不构建安装包：

```bash
args=(--head-only --strict-hygiene)
if [ "${BUILD_INSTALLER:-false}" != "true" ]; then args+=(--skip-installer); fi
./packaging/verify-publish-snapshot.sh "${args[@]}"
```

`build_installer=true` 时才把 `--skip-installer` 去掉；`--skip-installer` 只跳过安装包，
`--skip-heavy` 未加，所以 driver 构建（`packaging/build-driver.sh`）仍会执行。安装包阶段用
镜像默认 Xcode 跑 Flutter release 构建，然后在同一默认工具链下运行整个
`packaging/build-installer.sh`（复用上一步的 Release App，包含 Swift MLX helper 构建与嵌入；
`engine/build-helper.sh` 自身要求 Swift ≥ 6.3，不满足即失败）。这个 job 构建的安装包是 ad-hoc 签名的验证产物，不会上传为 Release 附件。

### 手工 Release 工作流（不进入自动 CI）

以下工作流与 arm64 / macOS 14.0 的发布契约适用于按 [RELEASING.md](../RELEASING.md) 为新版本
创建的新 tag（`v1.4.0` 为最新已发布版本）；legacy `v1.3.0` tag 的发布二进制按其冻结源码
为 universal、macOS 12.0+，不由当前 `main` 重建。

配置文件：

- `.github/workflows/release-build.yml`：**Release build (unsigned macOS candidate)**。
  仅 `workflow_dispatch`，输入 `source_sha` 与 `release_tag`；`permissions: contents: read`。
  三个 job 各自 checkout `ref: inputs.source_sha` 并运行同一冻结源码校验（要求 `HEAD`、
  `source_sha` 与已存在 tag 指向同一个冻结提交，tag 等于 `vMAJOR.MINOR.PATCH` 且匹配
  `soundcore-manager/pubspec.yaml`）：
  - `static-checks`（`macos-26`，与 `build` 并行，不装 Flutter）：运行 `offline-checks` 等效门禁
    （`verify-license.sh`、`verify-r4.sh` 静态、`check-deps-license.sh`、
    `run-packaging-tests.sh`、bridge/driver 测试与 shellcheck）以及 `pcm2text engine offline
    tests`（`engine/tests/run.sh`，只读 toolchain guard 要求 Xcode `>= 26.4` / Swift `>= 6.3`）；
  - `build`（`macos-26`，所有步骤使用镜像默认 Xcode 26.6，不设置 `DEVELOPER_DIR`）：先运行
    `verify-license.sh` / 静态 `verify-r4.sh` / `check-deps-license.sh` 快速门禁，再运行
    `verify-publish-snapshot.sh --head-only --strict-hygiene --hygiene-only`（只用
    `git archive HEAD` 物化冻结树并做 strict 卫生 / allowlist 与私有路径检查，不再重复全量
    `flutter test`、analyze、debug App 或驱动构建）；随后用固定 SHA 的 `actions/cache` 恢复
    SwiftPM 仓库缓存与 `engine/.build/Cmlx.xcframework.zip`（`build-helper.sh` 仍校验固定
    SHA-256）、`flutter pub get --enforce-lockfile`、`flutter build macos --release`
    （镜像默认 Xcode 26.6）、`bash packaging/build-engine.sh`（Swift MLX helper，arm64 /
    macOS 14.0，固定预编译 `Cmlx`，无 Metal toolchain；toolchain guard 要求 Xcode `>= 26.4`
    / Swift `>= 6.3`，随后两条 `cmp` 校验 vendored NOTICE/ACKNOWLEDGMENTS）、
    `./packaging/build-driver.sh`、`./packaging/build-installer.sh`（复用上一步的 Release App）、
    `git checkout HEAD -- soundcore-manager/macos/Podfile.lock`、
    `verify-r4.sh --require-deployable`（校验 App 主可执行文件 / `App.framework` AOT /
    `FlutterMacOS.framework` 的 arm64 slice、bridge 与 helper 的 arm64-only / minos 14.0、
    helper rpath / 依赖 / 无 XKCP 符号、`pcm2text-libs/` 两个 sidecar、安装包 Distribution
    `hostArchitectures="arm64"` 与 `os-version min="14.0"`、manifest 的 `pcm2text_sha256` /
    `pcm2text_source=mlx-swift` / `pcm2text_mlx=mlx-swift 0.33.1 / mlx-audio-swift v0.2.2`
    并拒绝旧 `pcm2text_backend_mode`）与 `release-assets.sh stage/verify`，然后只上传中间
    artifact `release-staging`（`overwrite: true`、保留 1 天）；
  - `upload-candidate`（`ubuntu-24.04`，`needs: [static-checks, build]`）：只有前两个 job 都
    成功后才运行；checkout 同一冻结源码、下载 `release-staging`、用 `release-assets.sh verify`
    再校验一次，然后上传唯一 `release-candidate` artifact（`overwrite: true`、保留 30 天）。
  该 workflow 不持有 secret，不签名、不公证、不写 Release；`static-checks` 或 `build` 失败时
  都不会生成 `release-candidate`。
- `.github/workflows/release-upload.yml`：**Release upload (draft only)**。仅
  `workflow_dispatch`，输入 `release_tag`、`source_sha`、`build_run_id`；最小权限
  `actions: read` + `contents: write`。它校验成功 build run 的 workflow 名称/提交/结论、
  tag 解析提交、候选资产精确文件集与 `SHA256SUMS.txt`、目标 Release `isDraft == true`，
  然后用 `RELEASE-NOTES.md` 覆盖 Draft 正文并 `gh release upload --clobber`，最后写出
  `release-upload-receipt` artifact。它不创建 Release、不修改 `isDraft`、不自动发布。

`packaging/ci/release-assets.sh` 的 `stage` 模式只能在冻结 checkout 的 `HEAD == source_sha`
且工作树干净时运行，生成并校验精确资产集（pkg、驱动 pkg、说明、uninstaller、manifest、根
许可材料、`LICENSES.tar.gz`、`git archive` 源码归档、`SOURCE-SHA.txt`、`RELEASE-INFO.txt`、
`RELEASE-NOTES.md`、`SHA256SUMS.txt`）；`verify` 模式可在 macOS 或 Linux 上只读校验已下载
候选，并核对源码归档的 `git archive` commit id 与冻结提交一致、归档内 `pubspec.yaml`
版本与 tag 一致、私有路径未进入归档、manifest 精确字段（含
`pcm2text_source=mlx-swift`、`pcm2text_mlx=mlx-swift 0.33.1 / mlx-audio-swift v0.2.2`，
且不得有 `pcm2text_backend_mode`），以及 `RELEASE-NOTES.md` 必须包含的披露与取值
（`未签名`、`未公证`、`SHA256SUMS.txt`、`SOURCE-SHA.txt`、`GPL-3.0-only`、
`Corresponding Source`、`全部软件依赖均采用 OSI 认可的开源许可`、`pcm2text`、`MLX`、
`safetensors`、`0.87–2.47 GB`、`arm64`、`macOS 14`、`模型权重`、`真机`、源码归档名、
tag、source SHA 与 `VERSION+BUILD_NUMBER`）；App 主可执行文件、`App.framework` AOT 与
`FlutterMacOS.framework` 均需包含 arm64 slice（由 `verify-r4.sh --require-deployable`
的 `check_release_app` 检查）。
工作流 YAML 契约、action commit SHA 固定、Draft 写入前复检与 staging/verify 负例由
`packaging/ci/tests/run-release-workflow-tests.sh`（当前 38 cases）覆盖，**但这些本地测试
不等于 GitHub Actions 已实跑**；首次真实运行必须记录 run URL/结果。完整维护者步骤、
Draft 复核、真机验收边界与许可/对应源码要求见 [docs/RELEASING.md](../RELEASING.md)。

## 2. 手动确定性门禁 / Manual deterministic gates

这些不需要 GUI、不需要真机、不需要 sudo，但很多是重型步骤；一次跑一个，别并行。

| 命令 / Command | 证明什么 / What it proves | 备注 / Note |
|---|---|---|
| `cd soundcore-manager && flutter analyze` | Dart 静态分析 | 与 CI 相同 |
| `cd soundcore-manager && flutter test` | 全量 Dart 测试 | 与 CI 相同；定向测试见下 |
| 记录 `soundcore-manager/lib/l10n/generated` 全文件的排序 `shasum -a 256` 清单 → `(cd soundcore-manager && flutter gen-l10n)` → 再比对清单 | `lib/l10n/generated/` 与 `lib/l10n/*.arb` 同步（`flutter test` 不会重新生成）；CI 另断言该目录 `git status --porcelain --untracked-files=all` 为空 | 与 CI 相同；不一致时重跑 `flutter gen-l10n` 并提交生成结果，禁止手改生成文件 |
| `cd soundcore-manager && flutter build macos --debug` | debug App 可编译，触发 `pod install` | 与 CI 相同 |
| `cd bridge && swiftc -O -swift-version 5 -target arm64-apple-macos14.0 -o /tmp/pcm2blackhole main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift -framework AVFoundation -framework CoreAudio`，再对二进制跑 `strings -a` 加 `grep -F` 检查三个标记（`--parent-pid`、`engine restart succeeded`、`--monitor-idle-sleep`），并运行 `/tmp/pcm2blackhole --self-test` | 桥接独立编译 + 标记 + 离线自测 | 与 CI 相同（CI 另 ad-hoc 签名并断言 `lipo -archs` 为 `arm64`、`vtool -show-build` minos 14.0）；`packaging/ci/check-helper-arch.sh` 只用于 `pcm2text`；`--parent-pid` 缺失 = 父进程监督失效 |
| `./packaging/verify-r4.sh` | 驱动改名/部署静态检查；缺产物报 SKIP | `packaging/verify-r4.sh:4-18` |
| `./packaging/verify-r4.sh --require-artifacts` | 缺 `dist/r4` 产物即 FAIL | 同上 |
| `./packaging/verify-r4.sh --require-deployable` | `dist/` 是一套一致、可安装的产物 | 安装前必跑；构建与 `build-installer` 说明见 [docs/install-from-source.md](../install-from-source.md) |
| `./packaging/verify-publish-snapshot.sh --hygiene-only` | 只物化发布树并运行卫生清单，不跑 pub get/analyze/test/构建；可加 `--strict-hygiene` | 决策前看清单（非 strict）；release-build 的快速门禁即 `--head-only --strict-hygiene --hygiene-only` |
| `./packaging/verify-publish-snapshot.sh --head-only` | 已提交 HEAD 树完整构建/测试 | 重型；脏工作树只警告 |
| `./packaging/verify-publish-snapshot.sh --head-only --strict-hygiene` | 发布签收：HEAD 树 + 卫生 allowlist | 最终签收用；见 §5 |
| `./packaging/verify-license.sh` | 许可文件、声明与公开身份讲的是同一个故事 | `packaging/verify-offline.sh` 的第一阶段 |
| `bash packaging/ci/run-packaging-tests.sh` | 同一批运行打包脚本测试与 CI 辅助脚本自测（`packaging/tests/*.sh` 与 `packaging/ci/tests/run-*.sh`），任一失败仍跑完其余项并汇总为失败 | 只读源码 + 临时目录，不构建安装包、不安装；内嵌 helper 用例只在已有 debug 构建产物时检查它（没有则 SKIP） |
| `bash packaging/ci/check-deps-license.sh` | `THIRD-PARTY.md` §5.1 的直接依赖集合/版本一致；`LICENSES/pub-dependencies.tsv` 全部行对照 `pubspec.lock` 全部 packages（direct + transitive）逐行校验 name/version/kind/license/obligations；`engine/Package.resolved` 驱动原生依赖校验（identity/version/revision/location + 包→SPDX 映射，许可族白名单 MIT / BSD-2-Clause / BSD-3-Clause / Apache-2.0 / ISC），`LICENSES/native-dependencies.tsv` 逐行校验（7 列格式同 pub 清单）；pub 清单的许可族白名单校验（第 4 列去掉括号注释后按 `+` 拆分，须全部属于允许的开源许可族或整体为“聚合许可”）；断言 helper 符号表不含 XKCP / Keccak / Kangaroo / FIPS202；`LICENSES/` 独立许可文本检查已映射分组（Flutter SDK、flutter_opus + libopus、pointycastle，共 6 个文件） | 与 CI 相同；不调用 Flutter、不联网 |
| `bash packaging/ci/check-helper-arch.sh <helper>` | 断言 `pcm2text` 的 `lipo -archs` 精确为 `arm64`（出现 `x86_64` 即失败）、`vtool -show-build` minos 14.0、`LC_RPATH` 恰为 `@executable_path/pcm2text-libs`、`otool -L` 只链接系统库与 `Cmlx.framework/Versions/A/Cmlx` / `libswiftCompatibilitySpan.dylib`，且 `nm` 无 XKCP / Keccak / Kangaroo / FIPS202 符号 | 与 CI 相同；只用于 `pcm2text`，桥接的架构/minos 由 CI 直接断言 |
| `bash packaging/ci/run-shellcheck.sh [--require]` | 对 CI 辅助脚本显式清单做 `shellcheck --shell=bash --severity=warning` | 本机缺 shellcheck 时默认打印显式 `SKIP` 并 exit 0；`--require` 缺工具 exit 2 |
| `bash packaging/ci/run-bench.sh [--list] [--out-dir DIR]` | 离线性能基准：3 组 15 条（Dart 热路径、桥接四档声场与热路径分配、日志队列吞吐），按带名称的回归阈值判定（关键基准为参考中位数的 5× 余量，日志队列吞吐按本机直写基线校准并设绝对下限） | 需 `flutter`/`swiftc`/`clang`/`python3`；不触碰音频设备、网络或安装器，私有临时目录退出即删；默认只打印摘要，`--out-dir` 才写出 `results.jsonl`/`results.json`；不接入 GitHub CI；自测 `packaging/ci/tests/run-bench-tests.sh` 由 `run-packaging-tests.sh` 通配执行（不要求 Flutter/swiftc/clang） |
| `bash blackhole-src/BlackHoleTests/run-host-tests.sh` | 驱动宿主侧断言（含 AddressSanitizer） | 只用临时目录与用户态 clang；不安装驱动、不提权 |
| `./packaging/build-driver.sh` | 从 `blackhole-src/` 构建并 ad-hoc 签 arm64-only、macOS 14.0 的 `D3200Mic.driver`（校验 `lipo -archs` 只有 `arm64`、`vtool` minos 14.0） | 只构建，不安装；构建步骤见 [docs/install-from-source.md 的「构建步骤」](../install-from-source.md#构建步骤) |
| `./packaging/build-installer.sh --build-app` | 构建 arm64 Release App、运行 `build-engine.sh` 构建并校验 Swift MLX `pcm2text`（arm64 / macOS 14.0）及 `dist/r4/pcm2text-libs/` 两个 sidecar、嵌入桥接与 helper、重签、打 arm64 / macOS 14.0+ 安装包 | 只构建，不安装；每次都会重建/校验 `pcm2text` 与 sidecars；构建步骤见 [docs/install-from-source.md 的「构建步骤」](../install-from-source.md#构建步骤) |
| `bash packaging/build-engine.sh [--rebuild]` | 构建 Swift MLX `pcm2text`（arm64 / macOS 14.0）与 `pcm2text-libs/{Cmlx.framework,libswiftCompatibilitySpan.dylib}`（固定 `mlx-swift` 0.33.1 / `mlx-audio-swift` v0.2.2 与官方预编译 `Cmlx`；无 CMake、无 Metal toolchain） | 只构建，不安装、不下载模型权重；首次需联网获取固定输入，之后由 `build-packaging/engine-cache` 缓存 |
| `bash engine/tests/run.sh` | `pcm2text` 离线 Swift 测试（weight-free `FakeBackend`；协议、VAD、生命周期、语言守卫与源码契约；所有子进程只绑定 `127.0.0.1:0`） | 需系统 `swiftc`（Swift ≥ 6.3）；不联网、不下载 MLX 运行库或模型权重 |
| `bash packaging/ci/release-assets.sh verify <dir> <sha> <tag>` | 校验已下载/已 staging 的 Release 候选：精确文件集、源 SHA/tag/版本、`SHA256SUMS.txt`、manifest 的 `pcm2text_sha256` 与 `pcm2text_source`/`pcm2text_mlx` 字段、源码归档与发布说明披露（含 `pcm2text`、`MLX`、`safetensors`、`0.87–2.47 GB`、`arm64`、`macOS 14`、模型权重、真机与 OSI/GPL 披露） | 只读；不构建、不联网、不改 `dist/`；首次 GitHub Actions 实跑仍需记录 run URL |

定向测试（改到哪个子系统就加跑对应文件；不要用它替代全量门禁）：

```bash
cd soundcore-manager
flutter test test/platform/bridge_parent_args_test.dart
flutter test test/platform/bridge_health_test.dart
flutter test test/ui/menu_bar_snapshot_test.dart
```

涉及界面文案、ARB 或菜单栏本地化时，另跑 `test/l10n/` 下的相关测试（如
`arb_parity_test.dart`、`arb_forbidden_token_test.dart`、`generated_code_test.dart`、
`en_length_budget_test.dart`、`app_locale_resolver_test.dart`、
`app_settings_locale_test.dart`）、`test/ui/settings_language_row_test.dart`、
`test/ui/en_layout_matrix_test.dart` 与 `test/tooling/` 的 `native_l10n_source_test.dart`、
`menu_bar_localization_test.dart`、`menu_bar_xib_strings_test.dart`；本地化源码卫生门禁
（`lib/l10n/` 之外的 `lib/**/*.dart` 不得新增中文字符串字面量，只白名单既有固定项）随全量
`flutter test` 运行。原生菜单栏语言切换用例见 §3。

桥接/soak 相关改动的非硬件验证是上面的独立 `swiftc` 编译 + 标记检查（以及
`--self-test`）；30 分钟 soak 属于硬件门禁（§4）。

### Debug helper 重嵌 / Re-embed the Debug helper

Flutter 的 macOS debug 构建不会重新编译或重新嵌入
`Contents/Resources/pcm2blackhole`：改过 `bridge/` 之后重新构建 Debug App，内嵌的仍可能是
上一次构建的二进制。`packaging/check-embedded-helper.sh` 是只校验门禁，
`packaging/verify-offline.sh` 的 embedded debug helper stage 也只校验不重嵌
（`packaging/verify-offline.sh` 的 `embedded debug helper` 阶段）。

`packaging/embed-debug-helper.sh` 负责重新编译并嵌入：

```bash
./packaging/embed-debug-helper.sh              # 重嵌入默认 Debug 产物并校验
./packaging/embed-debug-helper.sh --check      # 只校验，不修改 app
./packaging/embed-debug-helper.sh --app "<app-bundle>"   # 指定 Debug app
./packaging/embed-debug-helper.sh --help
```

- 默认 app 路径：`soundcore-manager/build/macos/Build/Products/Debug/D3200 Bridge.app`
  （产品名取自 `packaging/product.env` 的 `APP_NAME`）。
- 默认模式：拒绝 `CFBundleIdentifier` 不是 `io.github.lionelsy.d3200bridge` 的 bundle，
  且只接受 Debug 构建产物（拒绝 `dist/`、Release 产物与 `/Applications` 下的 App）→
  在临时目录用 `swiftc -swift-version 5 -target arm64-apple-macos14.0` 现编 arm64 桥接并
  ad-hoc 签名（无 entitlements） → 覆盖 `Contents/Resources/pcm2blackhole`
  并给 helper 做 ad-hoc 签名 → 用
  `soundcore-manager/macos/Runner/DebugProfile.entitlements` 给 app 做 ad-hoc 重签 →
  调用 `packaging/check-embedded-helper.sh` 校验，最后输出 `EMBED-DEBUG-HELPER: OK`。
- `--check`：只现编并 ad-hoc 签一份临时 helper，再让 `packaging/check-embedded-helper.sh`
  对比 app 里的 helper；不写 app、不重签 app，退出码与 checker 一致。新构建 Debug App 后、
  或不确定内嵌 helper 是否过期时先用它检查。
- 先退出正在运行的 Debug App 再重嵌；脚本只影响指定的 Debug 构建产物，不改 `dist/`、
  Release 构建产物、`/Applications`、HAL 驱动或运行中的 App，也不提权。

## 3. GUI 门禁 / GUI gates

需要已登录的 macOS GUI 会话（WindowServer）。CI 不运行这些；无 GUI 时记 BLOCKED。

原生 RunnerTests（先构建 debug App，让 `macos/Pods` 与 `Podfile.lock` 同步；
否则 `xcodebuild test` 会在 `[CP] Check Pods Manifest.lock` 阶段中止，
`packaging/verify-offline.sh` 的 RunnerTests 阶段）：

```bash
cd soundcore-manager
flutter build macos --debug
xcodebuild test -quiet \
  -workspace macos/Runner.xcworkspace \
  -scheme Runner \
  -configuration Debug \
  -destination 'platform=macOS' \
  -only-testing:RunnerTests
```

`./packaging/verify-offline.sh` 覆盖同一条链的本地门禁：许可检查、`engine/tests/run.sh`、
gen-l10n 新鲜度、analyze、全量 `flutter test`（含临时 HOME 隔离检查）、debug 构建、
上面的 RunnerTests、桥接 arm64 / macOS 14 编译与标记、debug helper 嵌入检查（脚本头见
`packaging/verify-offline.sh` 顶部注释；RunnerTests 从 xcresult 统计并打印
`Executed N tests`，低于 400 或出现 failed/skipped 即失败；embedded debug helper 检查只
校验不重嵌）。
它包含 GUI 步骤：没有 GUI 会话时，手动跑其余 stage 并把 RunnerTests 记为 BLOCKED，
不要把整个脚本报成 PASS。

RunnerTests 中的语言切换用例覆盖：原生菜单栏内置中文默认表、Dart 通过
`updateLocalization` 推送 `{locale, strings}` 后静态菜单 / popover 行标题 / 声场 chip /
默认输入行 / 辅助功能标签 / tooltip 的切换、过渡期冻结标签双表匹配、`revision` 触发重绘、
`force` 刷新并重测高度、提醒时间格式 locale 与畸形载荷拒绝，以及 bundle 声明
`CFBundleLocalizations`（`en` + `zh-Hans`）、`Bundle.main.localizations` 含 `zh-Hans`、
`zh-Hans.lproj/InfoPlist.strings` 恰有四个权限说明键
（`soundcore-manager/macos/RunnerTests/MenuBarLocalizationTests.swift` 与
`RunnerTests.swift`）。这些用例同样需要已登录的 macOS GUI 会话，不进 CI；无 GUI 时记
BLOCKED。它们只验证原生层行为，不等于真机界面语言切换、主菜单或权限弹窗语言已经验收；
真机确认前不得记为已验证。

debug 产物名由 `soundcore-manager/macos/Runner/Configs/AppInfo.xcconfig` 的
`PRODUCT_NAME` 决定（当前是 `D3200 Bridge`）。`packaging/verify-offline.sh` 的
`DEBUG_APP` 与 `soundcore-manager/scripts/debug-mac.sh` 必须使用同一个名字；若再次改名，
请同步这两处，否则 embedded debug helper stage 会因找不到 App 路径而失败——那是脚本漂移，
不是代码回归。

App 冒烟（发布脚本用的 `APP_NAME` 在 `packaging/product.env`。debug 构建会占用
`127.0.0.1:17890`，若 App 内含 helper 还会启动它；先退出已安装版本）：

```bash
open "soundcore-manager/build/macos/Build/Products/Debug/D3200 Bridge.app"
```

## 4. 硬件门禁 / Hardware gates

需要真实 D3200（蓝牙设备 `soundcore Work`）与真实的虚拟麦克风 `soundcore Work`
（`D3200Mic.driver` 提供的 HAL 设备；它与同名的蓝牙设备不是同一对象）。没有真机时全部
记 BLOCKED，不能因为「代码看起来对」就记绿。命名契约见 `CONTRIBUTING.md` §5 与
`blackhole-src/BlackHole/BlackHole.c` 的 `kDriver_Name`；链路是
48 kHz / PCM16 / 单声道、`127.0.0.1:17890`
（`soundcore-manager/lib/audio/pcm_tap.dart` 的 48 kHz 注释与 `defaultPort`）。

按改动范围选择：

1. **BLE 配对/扫描/电量**：在 App 的扫描页配对 `soundcore Work`，确认重连与断开恢复。
2. **设备按键录音**：设备按键开始/暂停/结束；确认 take 保留、状态 0 与随后的 1A0A
   `done` 不混淆。
3. **自动删除**：只验证 App 自己 start（探测确认设备空闲）并自己 stop、实时 final 为
   `done`、本地 `.opus` 完整且 manifest `payloadBytes` 精确相等的会话；设备按键、暂停、
   断连、探测超时的 take 必须保留（判据在
   `soundcore-manager/lib/state/device_delete_policy.dart`，fail-closed）。不满足前置条件
   时记 BLOCKED，不要用「看起来删了」代替证据。
4. **Typeless 端到端**：Typeless 选择虚拟麦克风 `soundcore Work`（或跟随默认输入且默认
   输入就是它），录一段并确认转写；选错麦克风是最常见的「没声音」。注意列表里可能同时
   出现名为 `soundcore Work` 的蓝牙设备与虚拟麦克风，选后者。
5. **30 分钟 soak**（部署机手动）：

   ```bash
   cd bridge
   ./soak-30m.sh --check    # 前置检查，不播音、不取锁
   ./soak-30m.sh            # 完整 30 分钟
   ```

   （[bridge/README.md](../../bridge/README.md) 的「自测（不接录音豆）」内 soak 段落；部署步骤与 soak 判定见 [DEPLOYMENT.md](../../DEPLOYMENT.md)。）

6. **驱动安装/HAL 重载**：`build-driver.sh` 与 `build-installer.sh` 只构建。安装驱动、
   重载 coreaudiod、覆盖安装后的首次 helper 延迟，都是维护者在部署机上的人工步骤，
   需要管理员权限；自动化门禁与 CI 不得执行。设备不出现时按 [INSTALL.md 的「常见问题」](../../INSTALL.md#常见问题)
   与 [bridge/README.md 的「故障排查」](../../bridge/README.md#故障排查) 处理，并结合 `packaging/install-notes.txt`
   记录（驱动装完通常需要 `killall coreaudiod`）。
7. **本地转写 helper 与模型**：真实 App 内下载 3 档 `mlx-community` MLX safetensors 模型、
   沙箱内 `pcm2text` 启动与预热、真实 D3200 音频（中文 / 中英混合）的转写质量 / 速度 /
   内存、长音频与 30 分钟 soak、自定义镜像；以及 macOS 14 / 15 实机运行（含随包
   `libswiftCompatibilitySpan.dylib` 的加载与 `Cmlx.framework` 在真实 App bundle 内的
   签名/运行）。这些项全部未完成真机验收，无对应环境时记 BLOCKED，不得因为离线契约测试
   或 CI helper 冒烟通过就记为已验证。

## 5. 发布快照门禁 / Publish snapshot gate

`packaging/verify-publish-snapshot.sh` 把「陌生人 clone 到的树」物化到临时目录再跑构建链，
从不改真实 index/refs/工作树；结束后用 SHA-256 指纹自证真实 index 未变。

模式：

- 默认：HEAD + 工作树 + 未跟踪文件，只按仓库内的 `.gitignore` 文件排除；不读用户级
  `core.excludesFile`，也不读 `.git/info/exclude`。即「把工作树按仓库 `.gitignore` 规则
  全部发布」。Default: HEAD + working tree + untracked files, excluding only the
  repository's own `.gitignore` rules (never a user-level `core.excludesFile` or
  `.git/info/exclude`), i.e. publishing the whole worktree as filtered by the repo's
  own ignore files.
- `--head-only`：只用 `git archive HEAD` 物化已提交树，等于一次普通 clone；工作树脏时
  打印 WARN 并忽略这些路径。发布签收必须用这个模式。
  `--head-only` materialises the committed HEAD tree with `git archive HEAD`;
  a dirty working tree is warned about and ignored.
- `--hygiene-only`：只物化并打印卫生清单，跳过 pub get/analyze/test/构建。
- `--strict-hygiene`：存在未 allowlist 的卫生发现即失败。
- `--skip-installer` / `--skip-heavy` / `--offline`：跳过安装包 / 跳过全部重型构建 /
  不访问网络。
- 只有目录本身是仓库根才算数：在无 `.git` 的导出目录（例如 GitHub 的 Download ZIP）里，
  或把导出目录放进另一个 checkout 的子目录时，脚本会直接报 `no git repository` 并 exit 1，
  不会拿父仓库的已提交子树冒充通过；请改用 §2 的手动步骤。
  Only the directory itself being the repository root counts: an export without
  its own `.git`, including one unpacked inside another checkout, exits 1 with
  `no git repository` instead of verifying the parent's committed subtree.

卫生 allowlist 是 `packaging/hygiene-allowlist.txt`，每行
`category<TAB>path<TAB>reason`：

- 键是 `category + path` 的精确匹配；大文件条目的动态大小不参与匹配。
  Exact `category + path`; the dynamic size of a large-file finding is not part of the key.
- 只允许 `absolute-home-path` 与 `large-file-over-1MiB` 两类；凭据形内容与 macOS 垃圾文件
  不能 allowlist。Only these two categories are allowlistable.
- 拒绝通配符、绝对路径、点段（`.`、`..`）、结尾 `/` 或实体为目录的条目、重复键与占位理由
  （`todo`/`tbd`/`pending`/`unknown`）。Wildcards, absolute paths, dot segments,
  directories (trailing slash or an actual directory in the snapshot), duplicates
  and placeholder reasons are rejected.
- allowlist 缺失或格式错误时门禁直接失败，不会静默当成空表。
  A missing or malformed allowlist fails the gate; it is never treated as empty.

当前只保留基础最小条目：检测器自身 + 三个合成测试夹具
（`soundcore-manager/test/platform/bridge_parent_args_test.dart`、
`soundcore-manager/test/ui/menu_bar_snapshot_test.dart`、
`soundcore-manager/test/asr/asr_redaction_test.dart`，后者仅向 `redactDiagnosticsText`
传入合成的主目录路径，测试本身从不读取该路径）。
不要把开发过程中的临时目录、构建产物、未发布的调查记录或旧驱动 bundle 路径加进 allowlist；
allowlist 只用于两类真实存在的误报（见上）。发布构建（`release-build.yml` 的 `build` job）
以 `--head-only --strict-hygiene --hygiene-only` 作为快速卫生门禁；发布签收仍只接受完整
`--head-only --strict-hygiene`：
先跑 `--hygiene-only`（非 strict）看清单，确认后由维护者在最终提交上跑 strict 签收。
`--head-only` 之外的模式不代表公开树，不应作为发布证据。

安装包文件名从 `packaging/product.env` 的 `INSTALLER_NAME` 读取，脚本里不硬编码产品名。
该文件是产品命名的唯一来源；缺失或 `INSTALLER_NAME` 为空/带路径时，安装包 stage
明确失败。The installer name comes from `INSTALLER_NAME` in
`packaging/product.env`; no product name is hardcoded in the gate.

## 6. 记录模板 / Record template

每次验收在 PR 或轮次报告里贴一张表（命令原文、树/提交、结果、证据位置）：

| 门禁 / Gate | 命令 / Command | 树 / Tree | 结果 / Result | 证据 / Evidence |
|---|---|---|---|---|
| CI | `.github/workflows/ci.yml` run URL | commit | PASS/FAIL | run log |
| analyze | `cd soundcore-manager && flutter analyze` | commit + dirty summary | | |
| test | `cd soundcore-manager && flutter test` | commit + dirty summary | | |
| debug build | `cd soundcore-manager && flutter build macos --debug` | commit + dirty summary | | |
| bridge | `swiftc ...` + `strings ...` | commit | | |
| native GUI | `xcodebuild test ... -only-testing:RunnerTests` | commit + macOS version | BLOCKED if no GUI | |
| snapshot | `./packaging/verify-publish-snapshot.sh --head-only --strict-hygiene` | HEAD | | |
| release build | `.github/workflows/release-build.yml` run URL | tag + source SHA | FAIL/BLOCKED if not run | run log / `release-candidate` |
| release upload | `.github/workflows/release-upload.yml` run URL | tag + source SHA | FAIL/BLOCKED if not run | `release-upload-receipt` / Draft URL |
| hardware | §4 checklist | device fw + macOS（含 macOS 14 / 15 实机与真实权重项） | BLOCKED if no device | |

一句话规则：**没跑的写 BLOCKED/NOT RUN，跑过的贴命令与输出，绝不把「应该没问题」写成 PASS。**
One-line rule: write BLOCKED/NOT RUN for what you did not run, paste the
command and output for what you did, and never turn "should be fine" into PASS.

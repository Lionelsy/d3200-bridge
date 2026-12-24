# 验证门禁 / Verification gates

[文档索引 / Documentation index](../README.md) · [架构 / Architecture](../architecture.md) · [从源码构建 / Build from source](../install-from-source.md) · [安装与迁移 / Install and upgrade](../INSTALL.md)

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

配置：`.github/workflows/ci.yml`。runner 为编号 `macos-26`（arm64，镜像默认 Xcode 26.6 / Swift ≥ 6.3），所有步骤使用该默认 Xcode；Swift MLX helper 构建与引擎离线测试步骤以只读门禁校验 Xcode ≥ 26.4 / Swift ≥ 6.3。Flutter 固定 3.50.0。CI 不配置签名身份、不读凭据；debug 构建与打包仅 ad-hoc 签名。

### `macos` job

依次运行：

```bash
flutter --version
cd soundcore-manager && flutter pub get --enforce-lockfile
# flutter gen-l10n 前后比较 lib/l10n/generated 全文件 SHA-256，并断言该目录无未提交改动
cd soundcore-manager && flutter analyze
cd soundcore-manager && flutter test --concurrency=3   # TMPDIR 为独立目录，并断言未写共享 AnkerRecorder
cd soundcore-manager && flutter build macos --debug
cd bridge && swiftc -O -swift-version 5 -target arm64-apple-macos14.0 -o "$RUNNER_TEMP/pcm2blackhole" \
  main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift \
  -framework AVFoundation -framework CoreAudio
codesign --force -s - "$RUNNER_TEMP/pcm2blackhole"
# 断言 lipo -archs 仅 arm64、vtool minos 14.0、三个 helper 标记与 --self-test
bash packaging/build-engine.sh
bash packaging/ci/check-helper-arch.sh dist/r4/pcm2text
# dist/r4/pcm2text --help 与 --parent-pid/未知模型类型冒烟、二进制与源码 marker 断言
```

它证明：l10n 生成物与 ARB 同步、Dart analyze 与全量测试（含源码卫生与英文布局）、debug App 可编译、桥接可编出 arm64-only/macOS 14.0 helper 并通过 `--self-test`、Swift MLX `pcm2text` 可构建且满足架构/rpath/依赖/无 XKCP 符号与生命周期标记契约。它不证明 native RunnerTests、Release 包/驱动、真实音频设备、BLE、自动删除或 Typeless 转写。

### `offline-checks` job

不安装 Flutter、不需要 GUI、不构建驱动或安装包。本地等效命令：

```bash
status=0
bash packaging/verify-license.sh || status=1
bash packaging/verify-r4.sh || status=1                  # 静态模式；无 dist/ 时产物检查 SKIP
bash packaging/ci/check-deps-license.sh || status=1
bash packaging/ci/run-packaging-tests.sh || status=1
bash engine/tests/run.sh || status=1
for t in bridge/tests/run-*.sh; do bash "$t" || status=1; done
bash blackhole-src/BlackHoleTests/run-host-tests.sh || status=1
command -v shellcheck >/dev/null 2>&1 || HOMEBREW_NO_AUTO_UPDATE=1 brew install shellcheck
bash packaging/ci/run-shellcheck.sh --require || status=1
exit "$status"
```

`check-deps-license.sh` 校验 `THIRD-PARTY.md`、`LICENSES/pub-dependencies.tsv`、`LICENSES/native-dependencies.tsv` 与 `pubspec.lock` / `engine/Package.resolved` 一致及许可族白名单；shellcheck 使用 `packaging/ci/run-shellcheck.sh` 内的显式列表加 `packaging/ci/tests/run-*.sh`（`--shell=bash --severity=warning`）。桥接与驱动宿主测试只使用临时目录与用户态编译器，不安装、不碰 HAL、不访问真实设备或网络。

### 手工 Release 工作流（不进入自动 CI）

- `.github/workflows/release-build.yml`（仅 `workflow_dispatch`，`permissions: contents: read`）：冻结 `source_sha` 与已存在 tag 必须指向同一提交且版本匹配 `pubspec.yaml`；`static-checks` 与 `build` 在 `macos-26` 并行，前者跑离线门禁与引擎测试，后者跑快速发布卫生快照、Flutter release、`build-engine.sh`、`build-driver.sh`、`build-installer.sh`、`verify-r4.sh --require-deployable` 与 `release-assets.sh stage/verify`，只上传中间 `release-staging`；`upload-candidate` 在 `ubuntu-24.04` 再校验并上传唯一 `release-candidate`。不持有 secret，不写 Release。
- `.github/workflows/release-upload.yml`（仅 `workflow_dispatch`，最小权限 `actions: read` + `contents: write`）：校验构建 run、tag/提交、资产集合、checksum 与 `isDraft == true`，写入前再次检查 Draft，再用 `RELEASE-NOTES.md` 更新正文并 `gh release upload --clobber`，最后复读校验并写 `release-upload-receipt`。绝不创建或自动发布 Release。

流程与检查清单见 [docs/RELEASING.md](../RELEASING.md)；测试在 `packaging/ci/tests/run-release-workflow-tests.sh`。本地测试通过不等于 GitHub Actions 已实跑；未运行的 workflow 不能写成 PASS。

手工 `publish-snapshot` job 对已提交 HEAD 运行 `./packaging/verify-publish-snapshot.sh --head-only --strict-hygiene [--skip-installer]`，不安装、不提权；`--strict-hygiene` 扫描绝对主目录路径、凭据形状、模型权重与 >1 MiB 文件。

## 2. 手动确定性门禁 / Manual deterministic gates

```bash
./packaging/verify-offline.sh            # 全量离线门禁（见下）
./packaging/embed-debug-helper.sh        # 重嵌 Debug helper 并校验
./packaging/embed-debug-helper.sh --check
bash packaging/verify-license.sh         # 许可、声明与产品身份一致
bash packaging/verify-r4.sh              # 静态检查；产物存在时逐项校验
bash packaging/verify-r4.sh --require-deployable   # 完整 dist 可部署（安装前必跑）
bash packaging/ci/check-deps-license.sh
bash packaging/ci/run-packaging-tests.sh
bash packaging/ci/run-shellcheck.sh [--require]
bash engine/tests/run.sh
for t in bridge/tests/run-*.sh; do bash "$t"; done
bash blackhole-src/BlackHoleTests/run-host-tests.sh
```

`packaging/verify-offline.sh` 依次检查许可、engine 测试、gen-l10n 新鲜度、`flutter analyze`、全量 `flutter test`（独立 `TMPDIR` 与 D13 断言）、P3 `HOME` 隔离、`flutter build macos --debug`、native RunnerTests、独立桥接编译与标记、Debug App 内嵌 helper 一致性以及临时基准残留；它不安装、不用 `sudo`、不触碰 HAL、不启动 helper 或 ffmpeg。RunnerTests 断言至少 400 条执行且通过、0 失败/跳过。

调试构建本身不重嵌 helper；需与当前 `bridge/` 同步时运行 `embed-debug-helper.sh`，它只修改 Debug App（不碰 `dist/`、Release、`/Applications` 或运行中的 App），以 ad-hoc 无 entitlements 签名 helper，并用 `DebugProfile.entitlements` 重签 App。`check-embedded-helper.sh <app> <helper>` 校验嵌入结果。

发布快照门禁 `packaging/verify-publish-snapshot.sh` 可用 `--head-only --strict-hygiene` 验收已提交树；默认模式本地会因私有文件与本机 `.git/info/exclude` 规则失败，属设计行为。`packaging/build-engine.sh` 负责把 Swift MLX `pcm2text` 构建到 `dist/r4/`，不下载模型权重、不安装、不提权。

## 3. GUI 门禁 / GUI gates

- native RunnerTests（`xcodebuild test ... -only-testing:RunnerTests`）需要登录的 macOS GUI 会话；不进入 CI，只能在真机手动运行并记录结果。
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

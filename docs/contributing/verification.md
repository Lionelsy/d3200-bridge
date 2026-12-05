# 验证门禁 / Verification gates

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

- runner `macos-14`；Flutter `3.50.0`（`INSTALL.md` 的「方式 B → 前提」；`pubspec.lock:903`
  要求 Flutter ≥ 3.47.0，`pubspec.lock:902` 要求 Dart ≥ 3.13.0）。
- `permissions: contents: read`；`concurrency` 取消同 ref 的旧运行；job 级
  `timeout-minutes`（主 job 45，手工 publish job 120）。
- 不配置签名身份、不读任何凭据；debug 构建只有 ad-hoc 签名
  （`soundcore-manager/macos/Runner.xcodeproj/project.pbxproj:594,670,726` 的
  `CODE_SIGN_IDENTITY = "-"`）。打包脚本同样只用 ad-hoc：
  `packaging/build-driver.sh:188`（`CODE_SIGNING_ALLOWED=NO`）、
  `packaging/build-driver.sh:262`（`codesign --force --deep -s -`）、
  `packaging/build-installer.sh:450,457`（`codesign --force -s -`）。打包脚本还会继续
  改动，行号会移动；找不到时按括号里的标记检索。
- 触发：`push` 到 `main`、所有 `pull_request`、`workflow_dispatch`。

CI 主 job 依次执行（与 workflow 文件一致）：

```bash
flutter --version
cd soundcore-manager && flutter pub get
cd soundcore-manager && flutter analyze
cd soundcore-manager && flutter test          # TMPDIR 指向 runner.temp/d13-tmp，并断言未写共享 temp 根
cd soundcore-manager && flutter build macos --debug
cd bridge && swiftc -swift-version 5 -o "$RUNNER_TEMP/pcm2blackhole" \
  main.swift AudioProcessor.swift DriftResampler.swift \
  -framework AVFoundation -framework CoreAudio
strings -a "$RUNNER_TEMP/pcm2blackhole" | grep -F -- '--parent-pid'
strings -a "$RUNNER_TEMP/pcm2blackhole" | grep -F -- 'engine restart succeeded'
```

这条 job 证明：Dart 代码通过 analyze 与全量单元/组件测试（含测试内 `git diff HEAD`
用例，checkout 提供 `.git`）、debug App 能编译、桥接能独立编译且保留
`--parent-pid` 与 `engine restart succeeded` 两个标记（标记契约见
`packaging/verify-offline.sh:112-120`）。

它**不**证明：原生 RunnerTests、Release App/安装包/驱动、真实音频设备、BLE、自动删除、
Typeless 转写。

手工触发的 `publish-snapshot` job 只跑已提交的 HEAD 树，默认不构建安装包：

```bash
args=(--head-only --strict-hygiene)
if [ "${BUILD_INSTALLER:-false}" != "true" ]; then args+=(--skip-installer); fi
./packaging/verify-publish-snapshot.sh "${args[@]}"
```

`build_installer=true` 时才把 `--skip-installer` 去掉；`--skip-installer` 只跳过安装包，
`--skip-heavy` 未加，所以 driver 构建（`packaging/build-driver.sh`）仍会执行。安装包是
ad-hoc 签名的验证产物，不是 Release 附件。

## 2. 手动确定性门禁 / Manual deterministic gates

这些不需要 GUI、不需要真机、不需要 sudo，但很多是重型步骤；一次跑一个，别并行。

| 命令 / Command | 证明什么 / What it proves | 备注 / Note |
|---|---|---|
| `cd soundcore-manager && flutter analyze` | Dart 静态分析 | 与 CI 相同 |
| `cd soundcore-manager && flutter test` | 全量 Dart 测试 | 与 CI 相同；定向测试见下 |
| `cd soundcore-manager && flutter build macos --debug` | debug App 可编译，触发 `pod install` | 与 CI 相同 |
| `cd bridge && swiftc -swift-version 5 -o /tmp/pcm2blackhole main.swift AudioProcessor.swift DriftResampler.swift -framework AVFoundation -framework CoreAudio`，再对二进制跑 `strings -a` 加 `grep -F` 检查两个标记 | 桥接独立编译 + 标记 | 与 CI 相同；`--parent-pid` 缺失 = 父进程监督失效 |
| `./packaging/verify-r4.sh` | 驱动改名/部署静态检查；缺产物报 SKIP | `packaging/verify-r4.sh:4-18` |
| `./packaging/verify-r4.sh --require-artifacts` | 缺 `dist/r4` 产物即 FAIL | 同上 |
| `./packaging/verify-r4.sh --require-deployable` | `dist/` 是一套一致、可安装的产物 | 安装前必跑；`INSTALL.md` 方式 A 的 build-installer 说明 |
| `./packaging/verify-publish-snapshot.sh --hygiene-only` | 只打印发布树卫生清单，不跑构建 | 决策前用它；**非 strict** |
| `./packaging/verify-publish-snapshot.sh --head-only` | 已提交 HEAD 树完整构建/测试 | 重型；脏工作树只警告 |
| `./packaging/verify-publish-snapshot.sh --head-only --strict-hygiene` | 发布签收：HEAD 树 + 卫生 allowlist | 最终签收用；见 §5 |
| `./packaging/verify-license.sh` | 许可文件、声明与公开身份讲的是同一个故事 | `packaging/verify-offline.sh` 的第一阶段 |
| `for t in packaging/tests/*.sh; do bash "$t" || break; done` | 打包脚本的定向测试：App 源码解析、校验和清单、驱动身份、内嵌 helper | 只用临时目录，不构建安装包、不安装；内嵌 helper 用例只在已有 debug 构建产物时检查它（没有则 SKIP） |
| `./packaging/build-driver.sh` | 从 `blackhole-src/` 构建并 ad-hoc 签 `D3200Mic.driver` | 只构建，不安装；`INSTALL.md` 方式 B 的构建步骤 |
| `./packaging/build-installer.sh --build-app` | 构建 App、嵌入桥接、重签、打安装包 | 只构建，不安装；`INSTALL.md` 方式 B 的构建步骤 |

定向测试（改到哪个子系统就加跑对应文件；不要用它替代全量门禁）：

```bash
cd soundcore-manager
flutter test test/bridge_parent_args_test.dart
flutter test test/bridge_health_test.dart
flutter test test/menu_bar_snapshot_test.dart
```

桥接/soak 相关改动的非硬件验证是上面的独立 `swiftc` 编译 + 标记检查；30 分钟 soak 属于
硬件门禁（§4）。

## 3. GUI 门禁 / GUI gates

需要已登录的 macOS GUI 会话（WindowServer）。CI 不运行这些；无 GUI 时记 BLOCKED。

原生 RunnerTests（先构建 debug App，让 `macos/Pods` 与 `Podfile.lock` 同步；
否则 `xcodebuild test` 会在 `[CP] Check Pods Manifest.lock` 阶段中止，
`packaging/verify-offline.sh:88-102`）：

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

`./packaging/verify-offline.sh` 覆盖同一条链的本地门禁：analyze、全量 `flutter test`、
debug 构建、上面的 RunnerTests、桥接编译/标记、debug helper 嵌入检查（脚本头
`packaging/verify-offline.sh:2-12`；RunnerTests 在 `:96-102`；桥接标记在 `:112-120`）。
它包含 GUI 步骤：没有 GUI 会话时，手动跑其余 stage 并把 RunnerTests 记为 BLOCKED，
不要把整个脚本报成 PASS。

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

   （`bridge/README.md` 的「30 分钟稳定性验收」段落。）

6. **驱动安装/HAL 重载**：`build-driver.sh` 与 `build-installer.sh` 只构建。安装驱动、
   重载 coreaudiod、覆盖安装后的首次 helper 延迟，都是维护者在部署机上的人工步骤，
   需要管理员权限；自动化门禁与 CI 不得执行。设备不出现时按 `INSTALL.md` 的故障排查与
   `packaging/install-notes.txt` 处理并记录（驱动装完通常需要 `killall coreaudiod`）。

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

当前只保留基础最小条目：检测器自身 + 两个合成测试夹具
（`soundcore-manager/test/bridge_parent_args_test.dart`、
`soundcore-manager/test/menu_bar_snapshot_test.dart`）。
不要把开发过程中的临时目录、构建产物、未发布的调查记录或旧驱动 bundle 路径加进 allowlist；
allowlist 只用于两类真实存在的误报（见上）。发布签收只接受 `--head-only --strict-hygiene`：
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
| hardware | §4 checklist | device fw + macOS | BLOCKED if no device | |

一句话规则：**没跑的写 BLOCKED/NOT RUN，跑过的贴命令与输出，绝不把「应该没问题」写成 PASS。**
One-line rule: write BLOCKED/NOT RUN for what you did not run, paste the
command and output for what you did, and never turn "should be fine" into PASS.

# 发布流程：未签名 macOS 二进制 Release

本文是维护者发布 `D3200 Bridge` 的单一操作说明。仓库源码始终公开；GitHub Releases 提供
由 GitHub Actions 从冻结 tag/SHA 构建的 **未签名、未公证** macOS 安装包。当前已发布
`v1.4.0`（提交 `a30abf7`，`1.4.0+15`，Apple Silicon（arm64）、macOS 14.0+，2026-12-23
发布），验证记录：`macOS CI` Run `51307652941`（两个 job 全绿，含 ShellCheck 0.12.0 与
Swift MLX `pcm2text`）、`Release build (unsigned macOS candidate)` Run `51323086459`
（11/11 步，54m 31s，`macos-26`）、`Release upload (draft only)` Run `51334611100`
（12/12 步，14/14 资产校验并上传）。legacy `v1.3.0` tag（提交 `f3fab08`）仍按其冻结源码
构建为 universal（arm64 + x86_64）、macOS 12.0+。`v1.4.0` 与 `v1.3.0` tag 均已存在且不可
移动；下一次发布须按 §3.1 先升高 `soundcore-manager/pubspec.yaml` 的短版本号并创建新 tag。
CI 不会代替人工审查或真机验收，也不会自动发布 Release。

## 1. 原则

- **冻结源码**：发布资产只从已推送到 GitHub 的 release tag 所指向的提交构建；tag 必须
  等于 `vMAJOR.MINOR.PATCH`，且与 `soundcore-manager/pubspec.yaml` 的短版本号一致。
  构建前校验 tag 指向、`HEAD`、`source_sha` 与 workflow dispatch 的提交完全一致；
  staging 前要求工作树干净（没有未提交的跟踪改动或未忽略的未跟踪文件），源码归档还
  必须带匹配 `source_sha` 的 `git archive` commit id 且归档内 `pubspec.yaml` 版本与 tag
  一致。
- **构建与上传分离**：
  - `.github/workflows/release-build.yml` 只有 `contents: read` 权限，不持有任何
    secret，不签名、不公证、不写入 Release；`static-checks` 与 `build` 并行运行离线
    门禁、快速卫生快照门禁（`--head-only --strict-hygiene --hygiene-only`）、构建和
    `verify-r4.sh --require-deployable`，两者都成功后才由 `upload-candidate` 再校验并
    把候选资产上传为 Actions artifact `release-candidate`。
  - `.github/workflows/release-upload.yml` 只有 `actions: read` 与 `contents: write`
    权限；它校验构建运行的提交与结论、tag、候选资产的精确文件集与全部 SHA-256、目标
    Release 必须是 Draft，然后才写入 Draft 的说明和资产。它不创建 Release，也不会把
    Draft 发布出去。
- **Draft 人工发布**：上传完成后由维护者在 GitHub 上审查 Draft、完成发布前检查清单，
  手动点击 **Publish release**。不要把上传成功当作已发布。
- **仍是无签名构建**：App 与驱动为 ad-hoc 签名，`D3200Bridge-Installer.pkg` /
  `D3200Mic-Driver.pkg` 未签名、未公证；没有 Apple Developer ID、证书或 notarization
  步骤。Release notes 必须明确说明，不能描述为“已签名”或“已公证”。
- **不修改本机构建产物**：`dist/` 仍是本机构建产物目录，不随仓库跟踪；发布资产只能由
  release workflow 生成，不把本机 `dist/` 手工上传为 Release。
- **引擎构建通道固定**：本地转写 helper `pcm2text` 是 Swift MLX 实现（arm64 / macOS 14.0+
  的单一目标），由 `packaging/build-engine.sh` 调用 `engine/build-helper.sh` 从固定版本的
  `mlx-swift` 0.33.1、`mlx-audio-swift` v0.2.2（均按 `engine/Package.resolved` 固定，使用
  `--force-resolved-versions`）与官方预编译 `Cmlx.xcframework`（0.33.1，SHA-256 固定）
  构建，不调用 `xcrun metal`，也不需要 CMake；产物为 `dist/r4/pcm2text` 与
  `dist/r4/pcm2text-libs/{Cmlx.framework,libswiftCompatibilitySpan.dylib}` 两个 sidecar。
  Release 构建只走这一通道，不存在旧的预编译 dlopen 通道切换。

## 2. Release 资产

`packaging/ci/release-assets.sh` 在 macOS 构建机上 staging 并再次校验以下精确集合；
`release-upload.yml` 上传前会在 Linux runner 上重新执行 `verify` 模式校验同一集合。
下表为当前 `main` 构建的新 tag 资产契约（`v1.4.0` 起为 arm64-only、macOS 14.0+）；legacy `v1.3.0` tag 的发布资产按其冻结源码生成
（universal、macOS 12.0+）。

| 资产 | 内容 |
|---|---|
| `D3200Bridge-Installer.pkg` | 一键安装包：App + `D3200Mic.driver`，arm64-only、macOS 14.0+，未签名/未公证；内嵌 arm64 `pcm2text` 与 `pcm2text-libs/` 两个 sidecar |
| `D3200Mic-Driver.pkg` | 独立驱动包，只安装/修复驱动（arm64-only、macOS 14.0+） |
| `INSTALL-NOTES.txt` | 随包安装说明，与 `packaging/install-notes.txt` 一致 |
| `uninstall.sh` | 卸载脚本；强制要求 root（未提权会直接退出），用 `sudo bash uninstall.sh` 或 `chmod +x uninstall.sh && sudo ./uninstall.sh` 执行（仓库内为 `sudo ./packaging/uninstall.sh`） |
| `build-manifest.txt` | 驱动 SHA-256、`pcm2text_sha256`、`pcm2text_source=mlx-swift`、`pcm2text_mlx=mlx-swift 0.33.1 / mlx-audio-swift v0.2.2`、构建指纹与 App 标记（不含已移除的 `pcm2text_backend_mode`） |
| `LICENSE`、`NOTICE`、`THIRD-PARTY.md` | 根目录许可、归因与第三方声明 |
| `LICENSES.tar.gz` | `LICENSES/` 目录的归档 |
| `D3200Bridge-<version>-source.tar.gz` | `git archive` 从冻结提交生成的完整源码归档（GPL Corresponding Source） |
| `SOURCE-SHA.txt` | 冻结源提交的完整 40 位 SHA |
| `RELEASE-INFO.txt` | `release_tag`、`version`、`build_number`、`source_sha` |
| `RELEASE-NOTES.md` | 由 `packaging/ci/release-notes-template.md` 渲染的发布说明；上传工作流用它覆盖 Draft 正文 |
| `SHA256SUMS.txt` | 除自身以外全部资产的 SHA-256，逐行 `HASH  filename` |

`SHA256SUMS.txt` 精确覆盖除自身以外的 13 个资产；必须把本 Release 的全部 14 个资产（13 个被校验文件 + `SHA256SUMS.txt` 本身）放在同一目录后校验：

```bash
shasum -a 256 -c SHA256SUMS.txt
# Linux 上可用：sha256sum -c SHA256SUMS.txt
```

全部 `OK` 才继续，任何 `FAIL`（含缺失文件）都不要安装。只校验部分已下载文件时，必须改用 `shasum -a 256 -c --ignore-missing SHA256SUMS.txt`；它只证明已下载文件未损坏，不证明资产集或 Release 完整。

`release-assets.sh` 还会校验：

- `SOURCE-SHA.txt` 与输入的 `source_sha` 完全一致；
- `RELEASE-INFO.txt` 的 `release_tag`、`version`、`build_number`、`source_sha` 与输入及
  `pubspec.yaml` 一致；
- 源归档只含 `D3200Bridge-<version>/` 前缀下的公开提交内容，必需文件存在，`git archive`
  commit id 等于 `source_sha`，归档内 `pubspec.yaml` 版本与 tag 一致，且不含 `dist/`、
  个人/内部目录或构建产物；`LICENSES.tar.gz` 只含 `LICENSES/` 且包含
  `LICENSES/SHA256SUMS` 与 `LICENSES/GPL-3.0.txt`；
- `build-manifest.txt` 具有合法的 `built_at` 时间戳、64 位小写 `driver_sha256` 与
  `pcm2text_sha256`（与 App 内嵌 helper 一致），以及精确的
  `driver_source=dist/r4/D3200Mic.driver`、`app_aot_marker=helper args parent-pid`、
  `app_name=D3200 Bridge.app`、`pcm2text_source=mlx-swift`、
  `pcm2text_mlx=mlx-swift 0.33.1 / mlx-audio-swift v0.2.2` 行，且不得出现已移除的
  `pcm2text_backend_mode` 字段；
- `RELEASE-NOTES.md` 含“未签名”“未公证”、`SHA256SUMS.txt`、`SOURCE-SHA.txt`、
  `GPL-3.0-only`、`Corresponding Source`、`全部软件依赖均采用 OSI 认可的开源许可`、
  `pcm2text`、`MLX`、`safetensors`、`0.87–2.47 GB`、`arm64`、`macOS 14`、`模型权重`、
  `真机`、源码归档名、release tag、source SHA 与 `VERSION+BUILD_NUMBER` 等必备披露，且
  没有未替换占位符；GPLv3 §6 对应源码说明由 `release-notes-template.md` 模板渲染保留
  （校验器只检查上述必备披露字符串）；
- 目录中没有任何多余文件、缺失文件、目录或符号链接。

## 3. 维护者操作步骤

以下命令均在仓库根目录、由有权推送的维护者执行；仓库源码始终公开，只有维护者明确授权时
才执行 Git 推送与 GitHub 发布动作。不需要 Apple Developer 账号、证书、Team ID 或签名
secret。

### 3.1 准备提交与 tag

1. 确认工作树干净、版本号正确（`soundcore-manager/pubspec.yaml` 的 `version` 例如
   `1.4.0+15`），并已在本地完成相关门禁。`v1.4.0` 与 `v1.3.0` tag 均已存在且不可移动；
   当前 `pubspec.yaml` 仍为 `1.4.0+15`，下一次发布前必须先在 `pubspec.yaml` 升高短版本号
   （见第 2 步），不能复用 `1.4.0+15` / `v1.4.0` 或 `1.3.0+14` / `v1.3.0`。
2. 确认要发布的提交已推送到 `main`；release tag 指向该提交：

   ```bash
   tag="v$(sed -n 's/^version:[[:space:]]*\([0-9][0-9A-Za-z.-]*\)+.*/\1/p' \
     soundcore-manager/pubspec.yaml | head -1)"
   git tag -a "$tag" -m "D3200 Bridge $tag"
   git push origin "$tag"
   sha="$(git rev-parse "$tag^{commit}")"
   ```

   不要使用 `git push --tags` 或 `--mirror`；只推送明确要发布的 tag。发布后不要移动或
   覆盖已存在的 tag。tag 使用公开版本 `vMAJOR.MINOR.PATCH`（例如 `1.4.0+15` 对应
   `v1.4.0`）；如果该 tag 已经存在，不要移动到新提交，而是先在 `pubspec.yaml` 升高
   短版本号并创建新 tag。当前 `pubspec.yaml` 为 `1.4.0+15`、`v1.4.0` tag 已存在且不可
   移动，下一次发布须先升高短版本号（如下一短版本 `1.4.1+N` 对应 `v1.4.1`）；legacy
   `v1.3.0` tag 的发布二进制保持 universal、macOS 12.0+。
3. 在 GitHub 仓库创建 **Draft Release**，tag 选择刚推送的 `$tag`，标题可用
   `D3200 Bridge $tag`。正文可以留空，上传工作流会用候选的 `RELEASE-NOTES.md` 覆盖
   Draft 正文。或者使用 `gh`：

   ```bash
   gh release create "$tag" --repo lionelsy/d3200-bridge --draft \
     --title "D3200 Bridge $tag" --notes "Pending verified candidate upload."
   ```

   **不要**此时点击 Publish，也不要在未建 Draft 的情况下运行上传工作流；上传工作流
   要求目标必须是 Draft。

### 3.2 构建候选

1. 打开 GitHub Actions → **Release build (unsigned macOS candidate)** → **Run
   workflow**。
2. **Use workflow from** 选择 tag `$tag` 或与该 tag 相同的提交（workflow 会校验
   `github.sha`、`HEAD`、`source_sha` 与 tag 指向同一个提交；`main` 已前移时会直接失败）。
3. 输入：
   - `release_tag`: `$tag`
   - `source_sha`: 完整 40 位小写 SHA（上面的 `$sha`）
4. 等待运行成功。该 workflow 的三个 job 共享同一冻结源码校验（checkout
   `ref: inputs.source_sha`，要求 `HEAD`、`source_sha` 与已存在 tag 指向同一提交，tag
   等于 `vMAJOR.MINOR.PATCH` 且匹配 `soundcore-manager/pubspec.yaml`）：
   - `static-checks`（编号 `macos-26`，与 `build` 并行，不装 Flutter）：运行 `offline-checks`
     等效门禁（`verify-license.sh`、静态 `verify-r4.sh`、`check-deps-license.sh`、
     `run-packaging-tests.sh`（含发布工作流与 `release-assets.sh` 测试）、
     `bridge/tests/run-*.sh`、驱动宿主测试与 shellcheck）以及 `pcm2text engine offline
     tests`（`engine/tests/run.sh`；只读 toolchain guard 校验 Xcode ≥ 26.4 与 Swift ≥ 6.3）；
   - `build`（编号 `macos-26`，所有步骤含 Flutter 构建使用镜像默认 Xcode 26.6，不覆盖
     `DEVELOPER_DIR`、不调用 `xcode-select`）：先运行快速 `verify-license.sh` / 静态
     `verify-r4.sh` / `check-deps-license.sh`，再执行
     `verify-publish-snapshot.sh --head-only --strict-hygiene --hygiene-only`（只用
     `git archive HEAD` 物化冻结树并做 strict 卫生 / allowlist 与私有路径检查，不再重复
     全量 `flutter test`、analyze、debug App 或驱动构建）；随后用固定 SHA 的
     `actions/cache` 恢复 SwiftPM 仓库缓存与 `engine/.build/Cmlx.xcframework.zip`
     （`build-helper.sh` 仍按固定 SHA-256 校验），在 `soundcore-manager/` 下执行
     `flutter pub get --enforce-lockfile` 与 `flutter build macos --release`，然后执行
     `bash packaging/build-engine.sh`（Swift MLX `pcm2text`，arm64 / macOS 14.0，固定
     `mlx-swift` 0.33.1 / `mlx-audio-swift` v0.2.2 与官方预编译 `Cmlx.xcframework`，无
     CMake、无 Metal toolchain，产出 `pcm2text-libs/` 两个 sidecar；toolchain guard 校验
     Xcode ≥ 26.4 / Swift ≥ 6.3；随后用 `cmp` 校验 `LICENSES/` 中 vendored
     NOTICE/ACKNOWLEDGMENTS 与固定检出逐字节一致）、
     `./packaging/build-driver.sh`、`./packaging/build-installer.sh`（复用上一步的 Release
     App，嵌入 arm64 桥接与 Swift MLX helper、重签并生成 arm64 / macOS 14.0+ 安装包）、
     恢复被 `pod install` 改写的
     `soundcore-manager/macos/Podfile.lock`（`git checkout HEAD -- soundcore-manager/macos/Podfile.lock`）、
     `verify-r4.sh --require-deployable`（含 App 主可执行文件 / `App.framework` AOT /
     `FlutterMacOS.framework` 的 arm64 slice、bridge 与 helper 的 arm64-only / minos 14.0、
     helper rpath / 依赖 / 无 XKCP 符号、`pcm2text-libs/` 两个 sidecar、安装包 Distribution
     `hostArchitectures="arm64"` 与 `os-version min="14.0"`、`pcm2text_sha256` 与
     `pcm2text_source` / `pcm2text_mlx` manifest 字段校验）与 `release-assets.sh stage` /
     `verify`（在干净工作树、`HEAD == source_sha` 下 staging）并打印 `SHA256SUMS.txt`，
     最后只上传中间 artifact `release-staging`（`overwrite: true`，保留 1 天）；
   - `upload-candidate`（`ubuntu-24.04`，`needs: [static-checks, build]`）：只有前两个 job
     都成功后运行，checkout 同一冻结源码、下载 `release-staging`、用 `release-assets.sh
     verify` 再校验一次，然后上传唯一 `release-candidate` artifact（`overwrite: true`，
     保留 30 天）。
5. 如果构建失败，记录失败步骤并按 §5 处理；不要拿失败的或本机的 `dist/` 去上传。

### 3.3 上传到 Draft

1. 记录成功构建的 run ID（Actions run URL 中的数字，或
   `gh run list --workflow release-build.yml --limit 5`）。
2. 打开 Actions → **Release upload (draft only)** → **Run workflow**，输入：
   - `release_tag`: `$tag`
   - `source_sha`: `$sha`
   - `build_run_id`: 成功构建的 run ID
3. 该 job 会：
   - 校验构建 run 为 `completed` / `success`、`workflow_dispatch`、workflow 名称和
     `headSha == $sha`；
   - 校验 GitHub 上 tag `$tag` 解析到 `$sha`；
   - 下载 `release-candidate` artifact，用冻结提交里的 `packaging/ci/release-assets.sh
     verify` 校验精确文件集、所有 SHA-256、源码/tag/版本信息与发布说明披露；
   - 要求目标 Release 已存在且 `isDraft == true`，并预检现有资产名都在候选集合内（若
     Draft 残留旧的多余资产则在上传前失败）；
   - 在写入前再次检查 Draft 状态，然后用 `RELEASE-NOTES.md` 更新 Draft 正文，
     `gh release upload --clobber` 上传全部资产；
   - 重新读取 Draft，确认仍为 Draft、全部资产状态为 `uploaded`、文件集与大小精确一致，
     写出 `release-upload-receipt` artifact。
4. 它**不会**调用 `gh release create`，不会把 `isDraft` 改为 false，也不会修改已发布
   Release。GitHub API 不提供“检查 Draft”与“写入资产”之间的原子事务；运行上传流程期间
   不要手动 Publish，若不慎在中间发布，立即停止并人工检查 Draft 与资产状态。

### 3.4 人工复核与发布前检查清单

在 GitHub Draft Release 页面逐项确认：

- [ ] Draft 的 tag 是 `$tag`，`SOURCE-SHA.txt` / `RELEASE-INFO.txt` / 构建日志都指向同一个
      `$sha`。
- [ ] 资产集合与 §2 表格一致，没有多余文件；下载整套资产后
      `shasum -a 256 -c SHA256SUMS.txt` 全部 `OK`。
- [ ] 正文明确写出 **未签名、未公证（unsigned / not notarized）**、App/驱动为 ad-hoc
      签名、无 Apple Developer ID、Gatekeeper 放行方式与“不要关闭 SIP/Gatekeeper”；
      并写明本版本仅支持 Apple Silicon（arm64）与 macOS 14 及以上、不包含任何模型权重，
      以及尚未在 macOS 14 / 15 实机与真实 D3200 音频 / 真实权重上完成验收；
      指向仓库 [INSTALL.md](../INSTALL.md) / [INSTALL.en.md](../INSTALL.en.md) 与
      [docs/migrate-from-preview.md](migrate-from-preview.md) /
      [docs/migrate-from-preview.en.md](migrate-from-preview.en.md)。
- [ ] 正文包含许可边界：自有代码 MIT（含 `engine/`）、上游 `soundcore-manager/` MIT、`blackhole-src/`
      可构建驱动代码与构建文件 GPL-3.0-only（上游文档与品牌素材不由本项目重新许可，
      `blackhole-src/README.md` 为本项目重写、按 MIT）、图片与品牌素材不在本项目 MIT 或
      GPL-3.0-only 授予范围内；当前依赖树中的全部软件依赖均采用 OSI 认可的开源许可，不含自定义许可、非商业许可或来源许可限制的组件（含 `engine/Package.resolved` 固定的 SwiftPM 依赖与官方预编译 `Cmlx.xcframework` 内组件；`swift-crypto` 内 vendored 的 XKCP 为 CC0 且未被链接）。BLE 由 App 内原生 Swift 层直接使用系统框架 CoreBluetooth，不引入第三方 BLE 组件。
- [ ] 正文指向同一 Release 的固定 tag 源码归档与 `LICENSE` / `NOTICE` /
      `THIRD-PARTY.md` / `LICENSES.tar.gz`，并保留 GPLv3 §6 对应源码说明。
- [ ] 正文没有把离线门禁说成真机验证；固件 03.56+ 绑定密钥认证未实现与高于 04.92 基线
      未验证的限制仍在。
- [ ] 仓库 `README.md` / `README.en.md` 的版本号、Release tag 与静态徽章链接，以及
      `INSTALL.md` / `INSTALL.en.md` 的版本号与 Release tag 已随本次版本更新（徽章不暗示
      任何第三方组件或图片已纳入 MIT/GPL）。
- [ ] **真机验收已完成适用的检查**（BLE 配对/连接、设备按键录音、自动删除、驱动安装/
      重载、CoreAudio 实际输出、Wi-Fi 导出/热点、30 分钟 soak 等；见
      [DEPLOYMENT.md](../DEPLOYMENT.md) 与
      [docs/contributing/verification.md](contributing/verification.md)）。发布前必须完成
      适用的真机验收并记录证据；没有真机或没有执行的项目必须记为 `BLOCKED` / 未验证，
      不能写成已验证，也不能把离线门禁写成硬件已验证。若真机验收未完成，保持 Draft，
      不应点击 Publish；确有外部原因需要发布时，必须由维护者记录例外并保留所有未验证
      声明。
- [ ] 只有完成以上复核后，才在 Draft 页面点击 **Publish release** 手动发布。

### 3.5 发布后核对

```bash
gh release view "$tag" --repo lionelsy/d3200-bridge --json isDraft,url,assets
```

确认 `isDraft == false`、资产列表完整、Release 页面可见。公开后不要再覆盖资产或移动
tag；如发现错误，发布新的补丁版本并在旧 Release 上注明。

## 4. 首次真实运行与本地验证

本地无法执行 GitHub Actions，能用确定性测试验证的是工作流 YAML 契约和
`release-assets.sh` 的 staging/校验行为：

```bash
bash packaging/ci/run-packaging-tests.sh
bash packaging/ci/run-shellcheck.sh --require   # 本机需要 shellcheck
```

其中 `run-release-workflow-tests.sh` 会断言：

- `release-build.yml` 仅 `workflow_dispatch`、`permissions: contents: read`、冻结
  `source_sha`/tag、三个 job（`static-checks` 与 `build` 并行在编号 `macos-26`，不装 Flutter
  的静态 job 保持离线；`upload-candidate` 在 `ubuntu-24.04` 且 `needs: [static-checks,
  build]`，只有它上传 `release-candidate`）、所有步骤使用镜像默认 Xcode 且不覆盖
  `DEVELOPER_DIR`、helper 步骤的 Xcode ≥ 26.4 / Swift ≥ 6.3 guard（用假
  `xcodebuild`/`swift` 实跑阈值矩阵：拒绝 26.3 / 6.3 与 26.3 / 6.2，接受 26.4 / 6.3 与
  26.6 / 6.3+）、`--head-only --strict-hygiene --hygiene-only` 快速快照门禁（不重复全量
  `flutter test`/debug App/驱动构建）、固定 SHA 的 `actions/cache` 与
  `actions/download-artifact`、经 `build-engine.sh` 构建 Swift MLX helper 并上传
  `release-candidate`，且不含 `secrets.`、`gh release` 或 `contents: write`；
- `release-upload.yml` 仅 `workflow_dispatch`、最小权限 `actions: read` +
  `contents: write`、校验 run/tag/资产/`isDraft`、写入前复检 Draft、只写 Draft、绝不创建或
  发布 Release；所有 release/CI actions 固定到完整 commit SHA，artifact 上传允许重跑覆盖；
- `release-assets.sh` 精确生成资产集合与 checksum，拒绝错误的 source SHA、tag、缺文件、
  多文件、私有路径或非 ASCII 根笔记进入源码归档、畸形/篡改 checksum、错误的 manifest/
  源码/tag/披露、越界 `LICENSES.tar.gz`、无匹配 commit id 的源码归档、脏工作树、非空输出
  目录与 `HEAD != source_sha`；支持从任意工作目录传入相对输出路径。

工作流的 action pin 批准表硬编码在两个测试脚本里，不存在独立的 actions allowlist 文件：`packaging/ci/tests/run-ci-workflow-tests.sh` 与 `packaging/ci/tests/run-release-workflow-tests.sh` 的 `ci_pins` / `release_pins` 表（包括 `actions/cache@v6.1.0` 与 `actions/download-artifact@v8.0.2`）。升级 action 或合并 Dependabot 的 actions PR 时，必须同步更新对应批准表（commit SHA 与版本注释）并使 `run-packaging-tests.sh` 通过，否则 CI 与 release workflow 的固定 SHA 校验会失败。`.github/dependabot.yml` 只为 `github-actions` 配置每月一次的 minor/patch 分组更新；定时 `pub` 更新已移除，因为 Dependabot 无法同步 `THIRD-PARTY.md` 与 `LICENSES/pub-dependencies.tsv`，每个 pub PR 都会无法通过 `packaging/ci/check-deps-license.sh`——pub 依赖需手动升级并同步许可清单（GitHub Dependabot 安全告警/安全更新由仓库安全设置决定，不受该文件影响）。

本地还可以对已下载的候选目录执行：

```bash
bash packaging/ci/release-assets.sh verify <assets-dir> <source-sha> <release-tag>
```

注意：**本地测试通过不等于 GitHub Actions 已实跑通过**。第一次真实构建/上传/发布必须
记录 run URL 与结果；未实际运行的 workflow 不能写成 PASS。

## 5. 失败、重跑与撤回

- **构建失败**：不要手工修改 tag 指向已发布版本；在修复合集提交后重跑构建。若 tag 尚未
  发布任何 Release，可由维护者决定删除并重建未公开的 tag；已发布 tag 永不移动。
- **上传部分失败**：Draft 可能只收到部分资产。修复原因后用同一 `build_run_id` 重跑
  上传工作流；`--clobber` 会替换同名资产，最终严格文件集校验要求没有多余资产。若 Draft
  里残留旧的多余资产，上传前预检会直接失败，先人工从 Draft 删除再重跑。
- **发现错误但尚未发布**：更新 Draft 前先重跑构建/上传；不要用本机产物临时替换。
- **已公开发布后发现错误**：不要在已发布的 Release 上替换资产或改 tag；发布下一个补丁
  版本，并在旧 Release 说明中标注问题与替代版本。
- **Draft 被误发布**：立即停止后续上传；按仓库安全/发布流程处理，不要在公开 Release 上
  删除或覆盖历史证据。

## 6. 相关文件

- `.github/workflows/release-build.yml`：只读构建候选。
- `.github/workflows/release-upload.yml`：仅 Draft 上传。
- `packaging/ci/release-assets.sh`：staging/verify 精确资产集。
- `packaging/ci/release-notes-template.md`：Release 正文必备披露模板。
- `packaging/ci/tests/run-release-workflow-tests.sh`：工作流 YAML 与 staging 行为测试。
- `packaging/build-driver.sh`、`packaging/build-installer.sh`、`packaging/verify-r4.sh`：
  被 release-build 调用的构建与部署门禁。
- [docs/README.md](README.md)：公开文档索引与语言标注。
- [docs/install-from-source.md](install-from-source.md) /
  [docs/install-from-source.en.md](install-from-source.en.md)：从源码构建前提与步骤。
- [docs/migrate-from-preview.md](migrate-from-preview.md) /
  [docs/migrate-from-preview.en.md](migrate-from-preview.en.md)：从旧版升级与迁移。
- [docs/architecture.md](architecture.md)：架构、默认值与术语。
- [docs/contributing/verification.md](contributing/verification.md)：验证门禁与真机边界。
- [DEPLOYMENT.md](../DEPLOYMENT.md)：部署、soak 与回滚。
- [INSTALL.md](../INSTALL.md)、[INSTALL.en.md](../INSTALL.en.md)、
  [THIRD-PARTY.md](../THIRD-PARTY.md)、[CONTRIBUTING.md](../CONTRIBUTING.md)：
  安装、许可与贡献约束。

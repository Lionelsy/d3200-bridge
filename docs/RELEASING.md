# 发布流程：未签名 macOS 二进制 Release

本文是维护者发布 `D3200 Bridge` 的单一操作说明。仓库源码始终公开；GitHub Releases 提供
由 GitHub Actions 从冻结 tag/SHA 构建的 **未签名、未公证** macOS 安装包。当前已发布
`v1.5.0`（提交 `dfade6b`，`1.5.0+16`，Apple Silicon（arm64）、macOS 14.0+，2026-12-24
发布为 Latest）：验证记录为 `macOS CI` Run `51542066046`（全绿）、候选构建 Run
`51545978606`（13m26s 全绿）与 Draft 上传 Run `51548520184`（全绿）；14/14 资产校验并上传，
`D3200Bridge-Installer.pkg` 23,724,180 字节。legacy `v1.3.0` tag（提交 `f3fab08`）仍按其
冻结源码构建为 universal（arm64 + x86_64）、macOS 12.0+。`v1.5.0`、`v1.4.0` 与 `v1.3.0`
tag 均已存在且不可移动；当前 `soundcore-manager/pubspec.yaml` 已升为 `1.6.0+17`，准备中的
发布 tag `v1.6.0` 尚未创建、尚未推送、尚未发布，下一次发布按 §3.1 创建并推送该 tag，不能
移动已发布 tag。当前 `main` 已换用单一 `.github/workflows/release.yml`
（自 `v1.5.0` 之后，下一次发布使用）；CI 不会代替人工审查或真机验收，也不会自动发布
Release。

## 1. 原则

- **冻结源码**：发布资产只从已推送到 GitHub 的 release tag 所指向的提交构建；tag 必须
  等于 `vMAJOR.MINOR.PATCH`，且与 `soundcore-manager/pubspec.yaml` 的短版本号一致。
  构建前校验 tag 指向、`HEAD`、`source_sha` 与 workflow dispatch 的提交完全一致；
  staging 前要求工作树干净（没有未提交的跟踪改动或未忽略的未跟踪文件），源码归档还
  必须带匹配 `source_sha` 的 `git archive` commit id 且归档内 `pubspec.yaml` 版本与 tag
  一致。
- **单一 workflow、两个 job 分离权限**：`.github/workflows/release.yml` 只有
  `workflow_dispatch`，输入 `release_tag` 与 `source_sha`。
  - `build`（`macos-26`，`permissions: contents: read`）不持有任何 secret，不签名、
    不公证、不写入 Release：校验冻结源码与 tag、运行 `bash packaging/verify.sh` 静态门禁，
    缓存 SwiftPM/Cmlx 后运行 `build-driver.sh`、`build-engine.sh` 与
    `build-installer.sh --build-app`（Flutter Release 重编、嵌入 helper、重签并生成安装包），
    恢复 `soundcore-manager/macos/Podfile.lock`，运行 `bash packaging/verify.sh --deployable`
    与 `release-assets.sh stage/verify`，只上传 `release-candidate` Actions artifact。
  - `upload-draft`（`ubuntu-24.04`，`needs: build`，`permissions: contents: write`）：
    在 Linux 上重新校验 `SHA256SUMS.txt`、`SOURCE-SHA.txt` 与 `release-assets.sh verify`；
    若该 tag 没有 Release，则用 `gh release create "$RELEASE_TAG" --draft ...` 自动创建
    Draft；若已有 Draft，则先预检现有资产名、更新正文并 `--clobber` 上传全部 14 个资产；
    若该 tag 已有非 Draft 的已发布 Release，则 fail-closed 拒绝写入；上传后复读 Draft
    确认仍为 Draft、文件集与大小精确一致并写 `release-upload-receipt` artifact。
- **Draft 人工发布**：上传完成后由维护者在 GitHub 上审查 Draft、完成发布前检查清单，
  手动点击 **Publish release**。`upload-draft` 绝不调用 Publish，也不会把 `isDraft` 改为
  false；不要把上传成功当作已发布。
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
`upload-draft` job 上传前会在 Linux runner 上重新执行 `verify` 模式校验同一集合。下表为
当前 `main` 构建的新 tag 资产契约（`v1.4.0` 起为 arm64-only、macOS 14.0+）；legacy `v1.3.0`
tag 的发布资产按其冻结源码生成（universal、macOS 12.0+）。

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
| `RELEASE-NOTES.md` | 由 `packaging/ci/release-notes-template.md` 渲染的发布说明；`upload-draft` 用它写入/覆盖 Draft 正文 |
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
   `1.6.0+17`），并已在本地完成相关门禁。当前 `pubspec.yaml` 为 `1.6.0+17`，准备中的
   tag 为 `v1.6.0`（尚未创建、尚未推送、尚未发布）；已发布的 `v1.5.0`、`v1.4.0` 与
   `v1.3.0` tag 均已存在且不可移动，下一次发布按第 2 步创建并推送 `v1.6.0` tag，不能复用
   或移动已发布 tag。
2. 确认要发布的提交已推送到 `main`；release tag 指向该提交：

   ```bash
   tag="v$(sed -n 's/^version:[[:space:]]*\([0-9][0-9A-Za-z.-]*\)+.*/\1/p' \
     soundcore-manager/pubspec.yaml | head -1)"
   git tag -a "$tag" -m "D3200 Bridge $tag"
   git push origin "$tag"
   sha="$(git rev-parse "$tag^{commit}")"
   ```

   不要使用 `git push --tags` 或 `--mirror`；只推送明确要发布的 tag。发布后不要移动或
   覆盖已存在的 tag。tag 使用公开版本 `vMAJOR.MINOR.PATCH`；如果目标 tag 已经存在，不要
   移动到新提交，而是先升高 `pubspec.yaml` 的短版本号并创建新 tag。
3. **不需要提前手工创建 Draft**：`release.yml` 的 `upload-draft` job 会在该 tag 没有
   Release 时自动用 `gh release create "$RELEASE_TAG" --draft ...` 创建 Draft；若已存在
   Draft 则更新它；若已存在已发布（非 Draft）Release 则失败。也可以事先手工创建 Draft
   （`gh release create "$tag" --repo lionelsy/d3200-bridge --draft --title "D3200 Bridge $tag" --notes "Pending verified candidate upload."`），但**不要**点击 Publish；上传流程只
   接受 Draft 作为写入目标。

### 3.2 触发构建与上传

1. 打开 GitHub Actions → **Release (unsigned macOS Draft)** → **Run workflow**。
2. **Use workflow from** 选择 tag `$tag` 或与该 tag 相同的提交（workflow 会校验
   `github.sha`、`HEAD`、`source_sha` 与 tag 指向同一个提交；`main` 已前移时会直接失败）。
3. 输入：
   - `release_tag`: `$tag`
   - `source_sha`: 完整 40 位小写 SHA（上面的 `$sha`）
4. 等待这一个运行完成；两个 job 共享同一冻结源码校验（checkout
   `ref: inputs.source_sha`，要求 `HEAD`、`source_sha`、dispatch 提交与已存在 tag 指向同一
   提交，tag 等于 `vMAJOR.MINOR.PATCH` 且匹配 `soundcore-manager/pubspec.yaml`）：
   - `build`（编号 `macos-26`，`permissions: contents: read`，所有步骤使用镜像默认
     Xcode 26.6，不覆盖 `DEVELOPER_DIR`、不调用 `xcode-select`）：运行
     `bash packaging/verify.sh` 静态门禁（许可/依赖清单/公开树卫生/l10n/身份/可选 shellcheck）；
     用固定 SHA 的 `actions/cache` 恢复 `~/Library/Caches/org.swift.swiftpm` 与
     `engine/.build/Cmlx.xcframework.zip`（`build-helper.sh` 仍按固定 SHA-256 校验）；
     `flutter pub get --enforce-lockfile` 后执行 `packaging/build-driver.sh`、
     `packaging/build-engine.sh`（Swift MLX `pcm2text`，arm64 / macOS 14.0，固定
     `mlx-swift` 0.33.1 / `mlx-audio-swift` v0.2.2 与官方预编译 `Cmlx.xcframework`，无
     CMake、无 Metal toolchain，产出 `pcm2text-libs/` 两个 sidecar）、`cmp` 校验 vendored
     NOTICE/ACKNOWLEDGMENTS 与固定检出逐字节一致，再执行
     `bash packaging/build-installer.sh --build-app`（在默认位置执行
     `flutter build macos --release`、嵌入 arm64 桥接与 Swift MLX helper、重签并生成
     arm64 / macOS 14.0+ 安装包）；恢复被 `pod install` 改写的
     `soundcore-manager/macos/Podfile.lock`（`git checkout HEAD -- soundcore-manager/macos/Podfile.lock`）；
     运行 `bash packaging/verify.sh --deployable`（App 主可执行文件 / `App.framework` AOT /
     `FlutterMacOS.framework` 的 arm64 slice、bridge 与 helper 的 arm64-only / minos 14.0、
     helper rpath / 依赖 / 无 XKCP 符号与字符串、`pcm2text-libs/` 两个 sidecar、安装包
     Distribution `hostArchitectures="arm64"` 与 `os-version min="14.0"`、`pcm2text_sha256`
     与 `pcm2text_source` / `pcm2text_mlx` manifest 字段等）；运行
     `bash packaging/ci/release-assets.sh stage dist release-candidate "$SOURCE_SHA" "$RELEASE_TAG"`
     与 `verify`（在干净工作树、`HEAD == source_sha` 下 staging）并打印 `SHA256SUMS.txt`；
     最后上传 `release-candidate` artifact（`overwrite: true`，保留 30 天）。
   - `upload-draft`（`ubuntu-24.04`，`needs: build`，`permissions: contents: write`）：
     checkout 同一冻结源码、下载 `release-candidate`；重新校验 `SHA256SUMS.txt`
     （Linux 用 `sha256sum -c`，缺失时退回 `shasum -a 256 -c`）、`SOURCE-SHA.txt` 等于
     `source_sha`、`release-assets.sh verify` 精确文件集/全部 SHA-256/源码/tag/版本与发布
     说明披露；随后调用 GitHub API 检查该 tag 的 Release：
     - 没有 Release（404）：核对 tag 提交等于 `source_sha`，执行
       `gh release create "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" --draft --verify-tag
       --title "D3200 Bridge $RELEASE_TAG" --notes-file candidate/RELEASE-NOTES.md` 创建 Draft；
     - 已有 Draft：核对 `draft == true` / `tag_name`，预检现有资产名都在候选集合内（若
       Draft 残留旧的多余资产则在上传前失败），再次读取确认仍为 Draft，然后用
       `RELEASE-NOTES.md` 更新正文并 `gh release upload --clobber candidate/*` 上传全部
       14 个资产；
     - 已存在非 Draft 的已发布 Release：直接 fail-closed 报错退出，不写入任何内容；
     - 重新读取 Draft，确认仍为 Draft、全部资产状态为 `uploaded`、文件集与大小精确一致，
       写出 `release-upload-receipt` artifact，并打印“保持未发布，需人工 Publish”提醒。
5. 如果运行失败，记录失败步骤并按 §5 处理；不要拿失败的或本机的 `dist/` 去上传。
6. GitHub API 不提供“检查 Draft”与“写入资产”之间的原子事务；运行 `upload-draft` 期间
   不要手动 Publish，若不慎在中间发布，立即停止并人工检查 Draft 与资产状态。

### 3.3 人工复核与发布前检查清单

在 GitHub Draft Release 页面逐项确认：

- [ ] Draft 的 tag 是 `$tag`，`SOURCE-SHA.txt` / `RELEASE-INFO.txt` / 构建日志都指向同一个
      `$sha`。
- [ ] 资产集合与 §2 表格一致（14 个），没有多余文件；下载整套资产后
      `shasum -a 256 -c SHA256SUMS.txt` 全部 `OK`。
- [ ] 正文明确写出 **未签名、未公证（unsigned / not notarized）**、App/驱动为 ad-hoc
      签名、无 Apple Developer ID、Gatekeeper 放行方式与“不要关闭 SIP/Gatekeeper”；
      并写明本版本仅支持 Apple Silicon（arm64）与 macOS 14 及以上、不包含任何模型权重，
      以及尚未在 macOS 14 / 15 实机与真实 D3200 音频 / 真实权重上完成验收；
      指向仓库 [INSTALL.md](../INSTALL.md) / [INSTALL.en.md](../INSTALL.en.md) 与
      [INSTALL.md](../INSTALL.md) 的「升级与迁移」与 [INSTALL.en.md](../INSTALL.en.md) 的
      Upgrade and migration 章节。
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
      [packaging/README.md](../packaging/README.md#部署机验收soak-与回滚) 与
      [docs/contributing/verification.md](contributing/verification.md)）。发布前必须完成
      适用的真机验收并记录证据；没有真机或没有执行的项目必须记为 `BLOCKED` / 未验证，
      不能写成已验证，也不能把离线门禁写成硬件已验证。若真机验收未完成，保持 Draft，
      不应点击 Publish；确有外部原因需要发布时，必须由维护者记录例外并保留所有未验证
      声明。
- [ ] 只有完成以上复核后，才在 Draft 页面点击 **Publish release** 手动发布。

### 3.4 发布后核对

```bash
gh release view "$tag" --repo lionelsy/d3200-bridge --json isDraft,url,assets
```

确认 `isDraft == false`、资产列表完整、Release 页面可见。公开后不要再覆盖资产或移动
tag；如发现错误，发布新的补丁版本并在旧 Release 上注明。

## 4. 本地验证与工作流维护

本地无法执行 GitHub Actions，能用确定性测试验证的是 `packaging/verify.sh`、静态门禁与
`release-assets.sh` 的 staging/校验行为：

```bash
bash packaging/verify.sh --require-shellcheck
cd soundcore-manager && flutter analyze && flutter test test/tooling/
# 有本地 dist/ 时（macOS）：
bash packaging/verify.sh --deployable
```

`release.yml` 的 action 固定到完整 commit SHA（`actions/checkout`、`subosito/flutter-action`、
`actions/cache`、`actions/upload-artifact`、`actions/download-artifact`），升级 action 或合并
Dependabot 的 actions PR 时必须人工核对并保持 commit SHA pin。`.github/dependabot.yml`
只为 `github-actions` 配置每月一次的 minor/patch 分组更新；定时 `pub` 更新已移除，因为
Dependabot 无法同步 `THIRD-PARTY.md` 与 `LICENSES/pub-dependencies.tsv`，每个 pub PR 都会
无法通过 `packaging/verify.sh` 的静态许可清单检查——pub 依赖需手动升级并同步许可清单
（GitHub Dependabot 安全告警/安全更新由仓库安全设置决定，不受该文件影响）。

本地还可以对已下载的候选目录执行：

```bash
bash packaging/ci/release-assets.sh verify <assets-dir> <source-sha> <release-tag>
```

注意：**本地测试通过不等于 GitHub Actions 已实跑通过**。新的单一 `release.yml` 首次
真实运行必须记录 run URL 与结果；未实际运行的 workflow 不能写成 PASS。

## 5. 失败、重跑与撤回

- **构建失败**：不要手工修改 tag 指向已发布版本；在修复合集提交后重跑构建。若 tag 尚未
  发布任何 Release，可由维护者决定删除并重建未公开的 tag；已发布 tag 永不移动。
- **上传部分失败**：Draft 可能只收到部分资产。修复原因后重新触发同一 workflow（同样输入
  `release_tag` / `source_sha`，在冻结提交上重建候选）；`upload-draft` 会用 `--clobber`
  替换同名资产，最终严格文件集校验要求没有多余资产。若 Draft 里残留旧的多余资产，预检会
  直接失败，先人工从 Draft 删除再重跑。
- **发现错误但尚未发布**：更新 Draft 前先重跑构建/上传；不要用本机产物临时替换。
- **已公开发布后发现错误**：不要在已发布的 Release 上替换资产或改 tag；发布下一个补丁
  版本，并在旧 Release 说明中标注问题与替代版本。
- **Draft 被误发布**：立即停止后续上传；按仓库安全/发布流程处理，不要在公开 Release 上
  删除或覆盖历史证据。

## 6. 相关文件

- `.github/workflows/release.yml`：单一发布 workflow（`build` 只读、`upload-draft` 仅写
  Draft，绝不自动发布）。
- `.github/workflows/ci.yml`：日常 CI（`hygiene` / `flutter` / `native`）。
- `packaging/verify.sh`：静态许可/卫生/身份门禁与 `--deployable` 产物验收。
- `packaging/ci/release-assets.sh`：staging/verify 精确资产集。
- `packaging/ci/release-notes-template.md`：Release 正文必备披露模板。
- `packaging/build-driver.sh`、`packaging/build-engine.sh`、`packaging/build-installer.sh`：
  被 release 的 `build` job 调用的构建脚本。
- [docs/README.md](README.md)：公开文档索引与语言标注。
- [docs/install-from-source.md](install-from-source.md) /
  [docs/install-from-source.en.md](install-from-source.en.md)：从源码构建前提与步骤。
- [INSTALL.md](../INSTALL.md) / [INSTALL.en.md](../INSTALL.en.md)：安装、升级与迁移提示。
- [docs/architecture.md](architecture.md)：架构、默认值与术语。
- [docs/contributing/verification.md](contributing/verification.md)：验证门禁与真机边界。
- [packaging/README.md](../packaging/README.md)：打包、部署机验收、soak 与回滚。
- [THIRD-PARTY.md](../THIRD-PARTY.md)、[CONTRIBUTING.md](../CONTRIBUTING.md)：许可与贡献约束。

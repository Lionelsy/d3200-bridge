# 发布流程：未签名 macOS 二进制 Release

本文是维护者发布 **D3200 Bridge** 的操作说明。GitHub Releases 资产统一由 `.github/workflows/release.yml` 从冻结 tag/SHA 构建并上传至 **Draft Release**，再由维护者人工核验后手动点击 **Publish release**（绝不自动发布，不上传本机 `dist/`，不配置 Apple Developer ID 签名或公证）。

- **当前版本**：当前源码 `1.7.1+19` 准备发布 **`v1.7.1`**（Apple Silicon / macOS 14.0+，取代未发布的冻结 tag `v1.7.0`）；最近已发布版本为 **`v1.6.0`**（`1.6.0+17`，提交 `42d5f6eb`，2026-12-25 发布为 Latest；`macOS CI` Run `51642907425` 9m25s、`release.yml` Run `51644923528` 13m32s，14/14 资产，`D3200Bridge-Installer.pkg` 23,823,626 字节）。
- **历史已发布版本**：`v1.5.0`（`dfade6b`）、`v1.4.0`（`a30abf7`）及面向 Intel Mac / macOS 12–13 的 legacy `v1.3.0`（`f3fab08`，universal）。已发布 tag 永不移动。

---

## 1. 工作流设计原则

`.github/workflows/release.yml` 为单一手动工作流（`workflow_dispatch`，输入 `release_tag` 与 `source_sha`），分两个权限隔离的 job：

1. **`build`**（`macos-26`，`permissions: contents: read`）：
   - 严格校验 `HEAD`、`source_sha`、dispatch 提交与已存在 tag 指向同一提交，且短版本与 `soundcore-manager/pubspec.yaml` 一致；
   - 运行 `bash packaging/verify.sh` 静态门禁；
   - 恢复 SwiftPM/Cmlx 缓存，依次执行 `build-driver.sh`、`build-engine.sh`、`build-installer.sh --build-app`（恢复 `Podfile.lock`）；
   - 运行 `bash packaging/verify.sh --deployable` 与 `packaging/ci/release-assets.sh stage/verify`；
   - 仅上传 `release-candidate` artifact，不写 Release。
2. **`upload-draft`**（`ubuntu-24.04`，`needs: build`，`permissions: contents: write`）：
   - 下载 `release-candidate` 并在 Linux 上复验 `SHA256SUMS.txt`、`SOURCE-SHA.txt` 与 `release-assets.sh verify`；
   - 若该 tag 尚无 Release，自动用 `gh release create --draft` 创建 Draft；若已有 Draft，更新正文并 `--clobber` 上传全部 14 项资产；若已存在非 Draft 的正式 Release 则直接 fail-closed 报错；
   - 复读确认仍为 Draft 且资产列表精确匹配，写出 `release-upload-receipt`。**绝不自动 Publish**。

---

## 2. 14 项 Release 资产清单

| 资产 | 说明 |
|---|---|
| `D3200Bridge-Installer.pkg` | 一键安装包（App + 驱动，arm64 / macOS 14.0+，未签名/未公证） |
| `D3200Mic-Driver.pkg` | 独立驱动安装包 |
| `INSTALL-NOTES.txt` | 随包安装说明（与 `packaging/install-notes.txt` 一致） |
| `uninstall.sh` | 驱动卸载脚本（要求 root，`sudo bash uninstall.sh`） |
| `build-manifest.txt` | 驱动与 `pcm2text` SHA-256 指纹及构建信息 |
| `LICENSE` / `NOTICE` / `THIRD-PARTY.md` / `LICENSES.tar.gz` | 开源许可、归因与第三方声明 |
| `D3200Bridge-<version>-source.tar.gz` | 冻结提交的 `git archive` 完整源码归档（GPLv3 §6 对应源码） |
| `SOURCE-SHA.txt` / `RELEASE-INFO.txt` / `RELEASE-NOTES.md` | 冻结提交 SHA、版本元数据与发布说明 |
| `SHA256SUMS.txt` | 除自身外全部 13 项资产的 SHA-256 校验清单 |

完整校验命令：
```bash
shasum -a 256 -c SHA256SUMS.txt
# 仅校验部分已下载文件：shasum -a 256 -c --ignore-missing SHA256SUMS.txt
```

---

## 3. 维护者发版步骤

### 3.1 准备版本提交与冻结 Tag
1. 升高 `soundcore-manager/pubspec.yaml` 版本号，更新 `CHANGELOG.md`，确保本地 `bash packaging/verify.sh --require-shellcheck`、`flutter analyze` 与测试通过，提交并推送 `main`，确认云端 `macOS CI` 全绿。
2. 创建并单推 annotated tag（**切勿使用 `git push --tags` 或 `--mirror`**）：
   ```bash
   tag="v$(sed -n 's/^version:[[:space:]]*\([0-9][0-9A-Za-z.-]*\)+.*/\1/p' soundcore-manager/pubspec.yaml | head -1)"
   git tag -a "$tag" -m "D3200 Bridge $tag"
   git push origin "$tag"
   sha="$(git rev-parse "$tag^{commit}")"
   ```

### 3.2 触发一键构建与 Draft 上传
1. 打开 GitHub Actions → **Release (unsigned macOS Draft)** → **Run workflow**。
2. **Use workflow from** 选择刚推送的 tag `$tag`（确保 `github.sha == source_sha`）。
3. 填入 `release_tag = $tag`、`source_sha = $sha`，点击 **Run workflow**（约 13 分钟自动完成构建并写入 Draft，无需事先手工建 Draft）。

### 3.3 人工复核与 Publish 检查清单
打开生成的 Draft Release 页面逐项确认：
- [ ] tag、title、`SOURCE-SHA.txt` 与构建日志一致；
- [ ] 资产精确为上述 **14 个**，无多余或缺失文件；
- [ ] 正文保留未签名/未公证与 Gatekeeper 提示、Apple Silicon / macOS 14+ 平台范围、MIT + GPL-3.0-only 许可边界与对应源码说明、诚实真机边界；
- [ ] 勾选 **Set as the latest release** 后手动点击 **Publish release**；
- [ ] 发布后确认：`gh release view "$tag" --repo lionelsy/d3200-bridge --json isDraft,url,assets` 返回 `isDraft: false` 与 14 个资产。

---

## 4. 故障处理与本地校验

- **构建或上传失败**：修复后在干净提交或新补丁版本重跑；严禁拿本机 `dist/` 临时上传，严禁移动已公开的 tag 或覆盖已发布资产。
- **本地验证**：
  ```bash
  bash packaging/verify.sh --require-shellcheck
  bash packaging/verify.sh --deployable                                   # 需先有本地 dist/
  bash packaging/ci/release-assets.sh verify <dir> <source-sha> <tag>     # 复验下载的候选目录
  ```
- **Actions 维护**：所有 GitHub Action 均固定到完整 commit SHA；`.github/dependabot.yml` 仅每月分组更新 `github-actions`（`pub` 依赖需手动升级并同步 `LICENSES/pub-dependencies.tsv` 与 `THIRD-PARTY.md`）。

---

## 相关文件

- `.github/workflows/release.yml` · `.github/workflows/ci.yml`
- `packaging/verify.sh` · `packaging/ci/release-assets.sh` · `packaging/ci/release-notes-template.md`
- [docs/install-from-source.md](install-from-source.md) · [packaging/README.md](../packaging/README.md) · [docs/contributing/verification.md](contributing/verification.md)

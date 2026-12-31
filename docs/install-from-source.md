# 从源码构建 D3200 Bridge

[English](install-from-source.en.md) · [安装指南](../INSTALL.md) · [项目首页](../README.md) · [文档索引](README.md)

> 普通用户直接从 [GitHub Releases](https://github.com/lionelsy/d3200-bridge/releases/tag/v1.10.0) 下载 `.pkg` 安装即可，不需要开发环境。本文只面向需要自行编译或调试的开发者；所有构建脚本均**只生成文件、不安装、不需要 `sudo`**。

---

## 1. 环境要求

| 项 | 要求 |
|---|---|
| 构建机 | Apple Silicon（arm64）+ **macOS 26.2+**（随 Xcode 26.4 宿主要求） |
| Xcode / Swift | **Xcode ≥ 26.4**（**Swift ≥ 6.3**，含 Command Line Tools） |
| Flutter | **3.50.0 stable**（含 CocoaPods；首次 `flutter build` 会执行 `pod install`） |
| 网络 | 首次构建需联网拉取 pub.dev、CocoaPods、`mlx-swift` 0.33.1 / `mlx-audio-swift` v0.2.2 与官方预编译 `Cmlx.xcframework`（SHA-256 固定，**无需 CMake 或 Metal Toolchain**；不下载模型权重） |
| 运行目标 | Apple Silicon（arm64）+ **macOS 14.0+**（不支持 Intel Mac；legacy `v1.3.0` 支持 Intel 与 macOS 12+） |
| 签名 | 无需 Apple Developer 账号；App 与驱动均为 ad-hoc 签名，pkg 未签名、未公证 |

干净检出公开仓库即可构建，无需额外补丁或私有文件。

---

## 2. 一键构建安装包

在**仓库根目录**按顺序执行两条命令：

```bash
./packaging/build-driver.sh
./packaging/build-installer.sh --build-app
```

- `build-driver.sh`：编译 arm64 / macOS 14.0 驱动 `D3200Mic.driver`，写入产品身份与许可声明，ad-hoc 重签并生成 `dist/r4/D3200Mic-Driver.pkg`。
- `build-installer.sh --build-app`：构建 Flutter Release App、编译并嵌入 `pcm2blackhole` 桥接与 Swift MLX `pcm2text`（含 `pcm2text-libs/` sidecar）、使用 `Release.entitlements` 重签、生成 `dist/D3200Bridge-Installer.pkg` 与 `dist/D3200Mic-Driver.pkg`，并在末尾自动运行 `./packaging/verify.sh --deployable`。

> **为什么需要 `--build-app`**：单独运行 `flutter build macos --release` **不会**重新编译或嵌入内置的 `pcm2blackhole` 和 `pcm2text`，可能混用旧 helper 导致启动失败。首次构建或改完代码验收时请始终使用 `--build-app`。

### 构建产物（`dist/`）

```text
dist/D3200 Bridge.app            # Release App（内嵌 pcm2blackhole + pcm2text）
dist/D3200Bridge-Installer.pkg   # 一键安装包（驱动 + App）
dist/D3200Mic-Driver.pkg         # 独立驱动包
dist/INSTALL-NOTES.txt           # 随包安装说明
dist/uninstall.sh                # 驱动卸载脚本
dist/build-manifest.txt          # 构建指纹
dist/SHA256SUMS                  # 本机构建校验和
```

> 本机构建的 `dist/` 仅供本地调试与验收，正式 Release 资产一律由 GitHub Actions `.github/workflows/release.yml` 从冻结 tag 构建，流程见 [RELEASING.md](RELEASING.md)。

---

## 3. 分模块调试与测试

### 只调试 Flutter App（Debug）
```bash
cd soundcore-manager
flutter pub get
flutter gen-l10n          # 改了 lib/l10n/*.arb 后同步生成文件
flutter analyze
flutter test --concurrency=3
flutter build macos --debug
```
如果改了 `bridge/` 并希望更新 Debug App 里的桥接 helper，在仓库根目录运行：
```bash
./packaging/embed-debug-helper.sh
```

### 只调试音频桥接（`pcm2blackhole`）
```bash
cd bridge
swiftc -swift-version 5 -target arm64-apple-macos14.0 -o pcm2blackhole \
  main.swift BridgePolicy.swift BridgeSelfTest.swift AudioProcessor.swift DriftResampler.swift \
  -framework AVFoundation -framework CoreAudio
./pcm2blackhole --self-test
```
更多桥接参数与 30 分钟 soak 见 [bridge/README.md](../bridge/README.md)。

### 只构建/测试本地转写引擎（`pcm2text`）
```bash
bash packaging/build-engine.sh   # 构建 dist/r4/pcm2text 与 pcm2text-libs/
bash engine/tests/run.sh         # 离线 Swift 测试（无权重、无网络）
```
HTTP API、优先级调度、`timestamps=1` 分段与生命周期标记见 [engine/README.md](../engine/README.md)。

### 本地静态与可部署校验
```bash
bash packaging/verify.sh --require-shellcheck   # 静态门禁（<5 秒）
bash packaging/verify.sh --deployable           # 验证已构建的 dist/ 产物
```

---

## 4. 常见构建问题

| 现象 | 处理方式 |
|---|---|
| 提示先运行 `build-driver.sh` 或驱动过期 | 先在仓库根目录执行 `./packaging/build-driver.sh` |
| 提示 `release app not found` 或缺 parent-pid 标记 | 使用 `./packaging/build-installer.sh --build-app` 完整重编 |
| Xcode / Swift 版本过低 | 确认 `xcodebuild -version` ≥ 26.4、`swift --version` ≥ 6.3 |
| `flutter build` 在 `pod install` 失败 | 检查 CocoaPods 安装、网络连通与 `flutter --version`（3.50.0 stable） |
| 桥接日志报 `device not found` | 目标机未安装驱动；构建脚本不安装驱动，请按 [INSTALL.md](../INSTALL.md) 安装 |

---

## 相关文档

- [INSTALL.md](../INSTALL.md)：安装、Gatekeeper 放行、首次配置与卸载
- [architecture.md](architecture.md)：音频链路、BLE、桥接队列与核心状态机
- [contributing/verification.md](contributing/verification.md)：CI 与手动验证门禁口径
- [RELEASING.md](RELEASING.md) · [packaging/README.md](../packaging/README.md)：发布流程与打包细节
- [LICENSE](../LICENSE) · [NOTICE](../NOTICE) · [THIRD-PARTY.md](../THIRD-PARTY.md)：MIT / GPL-3.0-only 许可边界与 OSI 依赖清单

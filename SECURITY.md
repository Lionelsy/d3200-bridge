# 安全策略（Security Policy）

> **非官方声明**：本项目为第三方社区开源工具，与 Anker Innovations、soundcore 及字节跳动 / 飞书（Lark）没有任何隶属、授权或背书关系；项目由个人维护、按原样提供（AS IS），不承诺固定响应时限。

## 支持的版本

| 版本 | 支持状态 |
|---|---|
| `1.10.x`（当前最新 `v1.10.0` / `1.10.0+22`） | 接收安全修复 |
| 更早版本 | 不再维护，请升级到最新 Release |

## 如何私下报告漏洞

1. **不要开公开 Issue。**
2. 请通过 **[GitHub Security Advisories](https://github.com/lionelsy/d3200-bridge/security/advisories/new)** 私下提交（仓库页面 **Security → Report a vulnerability**）。
3. 报告中请附受影响版本/提交、macOS 与芯片信息、最小复现步骤、影响范围，以及**脱敏后的**日志。

### 日志脱敏清单
提交前请删除或替换：
- API Key、Bearer token、`Authorization` 头、`X-D3200-Token`、Wi-Fi 热点 SSID/密码；
- 设备序列号、MAC 地址、配对/解密文件（`keys.json` 等）；
- 含用户名的本机绝对路径（保留 `~/…` 即可）、真实录音与转写内容。

桥接日志位于 `~/Library/Containers/io.github.lionelsy.d3200bridge/Data/Library/Logs/soundcore-bridge.log`（含 `.log.1`），或在 App「设置 → 存储与诊断」一键导出自动脱敏的诊断包。

---

## 威胁模型与已知设计边界

本项目默认按 **单用户 Mac** 场景设计，以下为当前架构的已知边界：

1. **回环 PCM 端口 `127.0.0.1:17890` 无鉴权**：仅绑定本机 IPv4 回环，设备录音期间同机其他进程可连接读取实时 PCM；多用户环境请通过系统账户隔离。
2. **Wi-Fi SoftAP 凭据与自签名 TLS**：导出热点凭据由 App 以本地毫秒时间戳生成（`WiFi-{ms}`），且导出客户端接受设备自签名证书；该流程仅用于近场直连设备热点，导出结束会自动关闭热点并恢复原 Wi-Fi，请勿在公共网络使用。
3. **未签名 / 未公证分发**：GitHub Releases 安装包由 GitHub Actions 从冻结 tag 自动构建（先入 Draft、人工核验 Publish），无 Apple Developer ID；安装前请校验 `SHA256SUMS.txt` 并仅单次放行 Gatekeeper，切勿关闭 SIP 或 Gatekeeper。
4. **多设备 BLE 绑定安全**：未绑定 App 不静默认领周边设备；连接他人已绑定设备需二次确认；重连自动校验设备序列号（SN），不一致时安全断开且不覆盖本地绑定。
5. **本地转写 helper（`pcm2text`）隔离边界**：
   - 仅绑定 `127.0.0.1` 动态端口，每次启动生成 256-bit 随机 token 经 `--token-stdin` 管道传入（不出现在进程参数、配置或日志中），全部接口含 `/health` 均要求 `X-D3200-Token`（缺失或错误即返回 `401`）；
   - 有界 4 线程工作池 + 请求体上限 256 MiB + 阶段超时，防慢连接阻塞；同用户进程仍可能访问同用户进程内存/stdin，边界同样为单用户 Mac；
   - helper 自身源码无出站网络调用，3 档本地模型目录按固定逐文件字节数与 SHA-256 校验（自定义镜像同样强制校验）；不内置模型权重或云端服务端。
6. **ASR 凭据与按需联网**：多服务配置存放在 `asr_profiles.json`（不含明文密钥），凭据按 profile 隔离保存在 macOS Keychain（`io.github.lionelsy.d3200bridge.asr`），Keychain 不可用时回退至容器内 `0600` 文件或内存；默认不联网、无后台轮询，只有用户主动下载模型、点击测试或发起/开启转写时才会发送请求。

---

## 供应链与构建安全

- 驱动、App、桥接与 `pcm2text` 均从公开源码与固定锁文件（`pubspec.lock`、`Podfile.lock`、`engine/Package.resolved`、SHA-256 固定的 `Cmlx.xcframework`）构建；BLE 直接使用系统 CoreBluetooth，不引入第三方 BLE 插件；构建脚本校验 helper 不含未链接的 XKCP 符号；所有 GitHub Action 固定到完整 commit SHA。

## 不在安全报告范围内

- Anker / soundcore / 飞书官方 App、固件或云服务本身的问题；
- 用户自行配置的第三方云端 ASR 服务与账号安全；
- 需要物理接触、社会工程或已获管理员权限才能利用的问题。

# 可选 ASR 示例（examples/asr-shims）

本目录是自行接入本地 ASR 的**可选示例**，供参考与调试使用，不是生产 ASR 服务，也不随
`D3200Bridge-Installer.pkg` 或驱动包打包。示例自身不内置模型、权重或运行时；示例按项目
MIT 许可（`Copyright (c) 2026 Lionelsy`，根 [LICENSE](../../LICENSE) 覆盖）。下文提到的
whisper.cpp、mlx-whisper 是各自的第三方项目，需自行安装，遵循各自的许可。

App 另有内置本地转写引擎（独立 Swift MLX helper `pcm2text`，arm64 / macOS 14.0+，随包
`Cmlx.framework` 与 `libswiftCompatibilitySpan.dylib`；用户按需下载 3 档 `mlx-community`
MLX safetensors 模型目录，约 0.87–2.47 GB，默认不启动、不下载权重，见根
[README.md](../../README.md) 与 [engine/README.md](../../engine/README.md)）；
本目录不是该实现的一部分，也不随安装包打包。

除内置本地引擎外，App 的自建 / 外部服务支持两种 ASR 协议：

- **OpenAI 兼容**：`GET /health`、`GET /v1/models` 探测，批量
  `POST /v1/audio/transcriptions`，可选 WebSocket 流式。
- **原生 `/inference`**：只以 `GET /health` 探测，固定批量 `POST /inference`，multipart
  字段为 `file`、`response_format=json`、可选 `language`；不发送 `model`，无需 API Key
  （API Key 留空时匿名发送）。

## 方式一：whisper.cpp server 直连（原生 `/inference`）

whisper.cpp server 原生提供 `/inference`，App 可直接连接，不需要 shim：

1. 按 whisper.cpp 的说明自行构建并启动 `whisper-server`，只绑定回环，例如监听
   `http://127.0.0.1:8080`（如 `--host 127.0.0.1 --port 8080` 加你的模型路径；具体参数以
   所用 whisper.cpp 版本为准）。
2. 在 App「设置 → 语音转文字」选择「云端 / 自定义」模式，点「添加服务」，服务商选
   `whisper.cpp` 预设：自动填入服务地址 `http://127.0.0.1:8080`、协议「原生 /inference」、
   传输模式「批量」，API Key 留空。
3. 在弹窗底部点「发送测试音频」验证，再点「保存」；确认可用后开启「录音时自动转写」开关。

App 不会请求 whisper.cpp server 的 `/v1/models`，也不使用 `model` 字段。如果服务地址填错
端口或服务未启动，探测会失败并保持 fail-closed（不影响录音与虚拟麦克风）。

## 方式二：mlx-whisper 的 OpenAI 兼容 shim（Apple Silicon）

`mlx-whisper` 没有 OpenAI 兼容 HTTP 接口，`mlx_whisper_shim.py` 用 Python 3 标准库提供
`GET /health`、`GET /v1/models` 与 `POST /v1/audio/transcriptions`，仅在实际转写时惰性
调用已安装的 `mlx-whisper`。`mlx-whisper` 需要 Apple Silicon。

1. 准备独立虚拟环境并安装 `mlx-whisper`（示例，位置可自定，勿提交到仓库）：
   ```bash
   python3 -m venv /tmp/mlx-asr-venv
   source /tmp/mlx-asr-venv/bin/activate
   pip install mlx-whisper
   ```
2. 启动 shim（默认只监听 `127.0.0.1:8390`）：
   ```bash
   python3 examples/asr-shims/mlx_whisper_shim.py
   # 可指定默认模型或端口：
   python3 examples/asr-shims/mlx_whisper_shim.py --model mlx-community/whisper-large-v3-turbo --port 8390
   ```
   未安装 `mlx-whisper` 时 `--help`、`/health` 与 `/v1/models` 仍可运行；第一次转写请求会
   导入 `mlx_whisper`，由它按所选模型从 Hugging Face 下载权重（需要联网、磁盘与首次等待
   时间），之后复用本地缓存。模型可通过表单的 `model` 字段或 `--model` 指定；本仓库与示例
   不包含任何权重或模型文件，shim 自身不内置运行时（`mlx-whisper` 由你自己安装）。
3. 在 App「设置 → 语音转文字」选择「云端 / 自定义」模式，点「添加服务」，服务商选「本地
   服务」预设：服务地址 `http://127.0.0.1:8390`、协议「OpenAI 兼容」、模型留空、API Key
   留空；在弹窗底部点「发送测试音频」验证后保存。

shim 每次转写只把上传的 WAV 写入临时文件，调用结束（无论成功或失败）立即删除；错误响应
为干净的 JSON，不返回路径或堆栈。上传字段为 `file`、可选 `model`、`language`、
`response_format`。

## 隐私与安全

- 两个示例服务都只应绑定回环 `127.0.0.1`；shim 默认 `127.0.0.1:8390` 且**没有鉴权**。不要把
  端口暴露到局域网或公网，也不要用路由器端口转发或裸反向代理公开它，否则任何人都能向
  你的机器上传音频并消耗模型资源。内置本地引擎 `pcm2text`（Swift MLX helper，随包
  `Cmlx.framework` 与 `libswiftCompatibilitySpan.dylib`）使用回环动态端口与每次启动的
  随机 token 鉴权，与这里无鉴权的示例 shim 不同，二者不要混用配置。
- 如果确实需要跨机器访问，请自行放在带 TLS 与鉴权的反向代理后面，并确认网络边界。
- 使用本地服务或 App 的内置本地引擎时音频不会离开本机（本地服务仍会发送到本机该端口上的
  服务进程）；使用云端 ASR 时音频会离开本机并受服务商条款约束。
- 示例按现状提供，不构成生产部署或安全边界承诺；请自行核对第三方模型、运行时与依赖的
  许可和安全更新。

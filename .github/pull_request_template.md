> 本项目是非官方、社区驱动的本地互操作工具，与 Anker Innovations、soundcore 及字节跳动 /
> 飞书（Lark）没有隶属、赞助或背书关系。提交前请确认没有包含密钥、序列号、个人路径或真实
> 录音内容。

## 摘要

<!-- 这个 PR 做了什么、为什么需要；关联的 Issue 用 "Closes #123" 写在下面 -->

## 变更类型

- [ ] Bug 修复
- [ ] 新功能
- [ ] 重构 / 性能
- [ ] 测试
- [ ] 文档 / 打包

## 关联 Issue

<!-- 例如 Closes #123；没有就写“无” -->

## 测试证据

> 只勾选实际运行过的项，并贴出命令与输出摘要（例如 `+12: All tests passed!`）。
> 不要只写“已测试”。

- [ ] `flutter analyze` 无 issue
- [ ] 相关 `flutter test <文件>` 通过（在下面列出文件）
- [ ] 涉及 `bridge/`：`swiftc` 编译通过
- [ ] 涉及原生菜单栏 / 窗口 / 退出流程：RunnerTests 通过
- [ ] 涉及打包或驱动脚本：实际运行过对应脚本，并确认**没有安装**任何东西
- [ ] 没有执行 `sudo`、没有安装驱动、没有写入 `/Library/Audio/Plug-Ins/HAL/`、没有 `killall coreaudiod`

```text
# 命令与输出摘要
```

## 真机项

当前没有常驻真机，请如实选择：

- [ ] 本 PR 不涉及真机行为
- [ ] 涉及真机行为，且已在真机验证（在下面写明设备型号/固件与 macOS 版本）
- [ ] 涉及真机行为，**未在真机验证**（在下面说明原因与残余风险）

```text
# 真机验证记录或未验证说明
```

## 许可与保密检查

> 许可已定稿：本项目自有代码（`bridge/`、`packaging/`、文档与 `soundcore-manager/` 的
> 本地修改与新增）按 MIT 授权；`blackhole-src/` 中可构建驱动的代码与构建文件按
> GPL-3.0-only；`soundcore-manager/` 上游代码保持 MIT；FlutterBluePlus 为非商业自定义
> 许可；图片与品牌素材不在本项目授权范围内。完整清单见 `LICENSE`、`NOTICE`、
> `THIRD-PARTY.md` 与 `CONTRIBUTING.md` §9。以下为事实与保密检查，非法律意见。

- [ ] 没有提交构建产物（`dist/` 产物、`bridge` 二进制、`build/`、`.dart_tool/`、`Pods/`）
- [ ] 没有提交本机绝对路径、API Key、序列号、Wi-Fi 密码、配对/解密材料或真实录音与听写文本
- [ ] 没有提交无权授权的第三方素材或代码（官方 PDF 全文、issue 快照、固件、新增图片等）
- [ ] 同意按发布版本中该文件适用的许可授权本 PR 的贡献（本项目不需要 CLA）
- [ ] 没有删除或改写 `soundcore-manager/LICENSE`、`blackhole-src/LICENSE` 中的上游声明，也没有把 BlackHole 源代码改标为 MIT

## 备注 / 残余风险

<!-- 已知限制、未覆盖的路径、需要维护者决定的事项 -->

# EZ Switch

在 Mac 上为 Codex、Claude Code、OpenCode 等工具提供统一的本地模型接口。客户端只需配置一次路由 ID，以后可在菜单栏切换供应商和模型，也可以让请求失败时自动切换。

**[下载最新版 DMG](https://github.com/LuohaoSun/ez-switch/releases/latest)** · Apple Silicon · macOS 13 或更高版本

![供应商与路由示意图，main 按顺序自动切换，sub 固定使用一个模型](Docs/images/route-preview.png)

## 安装与升级

打开 DMG，将 EZ Switch 拖入「应用程序」。应用采用 ad-hoc 签名，未经 Apple 公证。若系统阻止首次启动，请先确认下载来源，再到「系统设置 → 隐私与安全性」选择「仍要打开」。

- **首次使用**　点击「开始使用」启动内置核心。同一台 Mac 的其他账户可以连接已有核心。
- **更新**　替换应用后，等正在处理的请求结束，由托管账户在「通用 → 核心」点击「更新核心」。从 1.x 升级请先看[迁移说明](Docs/core-2.0.md#从-1x-迁移与停止)。
- **日常运行**　退出菜单栏应用后核心继续转发。重启 Mac 后需重新打开应用，也可开启「登录时启动」。

## 快速接入

1. 在「供应商与路由」添加供应商，填写 API Key 和 Base URL，启用所需接口并选择模型。
2. 把模型拖入 `main` 路由，点击选中。需要自动切换时，按优先级排列备用模型并打开「自动切换」。
3. 在「通用 → AI 接入提示词」选择客户端，或按下表手动配置 OpenAI 兼容工具。

| 客户端设置 | 默认示例 |
| --- | --- |
| Base URL | `http://127.0.0.1:8788/v1` |
| API Key | `local`（占位值） |
| Model | `main` |

支持 OpenAI Chat Completions、Responses、Images，以及 Anthropic Messages 和 Gemini 原生接口。上游需支持客户端使用的协议，例如 Codex 需要 Responses。

## 请求监控

在「活动」查看请求时间线。即使自动切换成功，也能展开之前失败的尝试，查看上游返回的错误摘要。

![近 60 秒请求时间线示意图，展示等待首字、生成、停顿、失败和切换成功](Docs/images/activity-preview.png)

点击菜单栏的分叉图标，展开路由即可切换模型或单独开关「自动切换」。开启后，当前模型遇到可重试的错误时会按候选顺序尝试下一项。点击「打开面板」进入「供应商与路由」。从 Token 监控面板底部或「监控 → 额度」进入[额度监控](Docs/quota.md)，查看订阅套餐、账户余额和 Key 限额。在「扩展」开启 Token 监控后，菜单栏会独立显示实时并发和预估 TPS。

## 安全与数据

**仅在信任所有本机账户和程序的 Mac 上使用。** 核心只监听 `127.0.0.1`，模型接口不校验客户端密钥。同机账户和程序可调用模型并管理共享配置。真实 API Key 由核心保存。

用量库不保存提示词、回答正文或密钥。活动记录仅保存在核心内存中，重启核心后清空。

[核心与故障排查](Docs/core-2.0.md) · [扩展与 CLI](Docs/extensions.md) · [用量统计](Docs/token-usage.md) · [活动与性能](Docs/activity.md) · [供应商预设](Docs/provider-presets.md) · [扩展开发](Docs/extension-architecture.md)

[MIT 许可](LICENSE) · [第三方声明](ThirdParty/README.md)

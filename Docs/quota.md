# 额度监控

从「监控 → 额度」或Token 监控面板底部的「额度」打开。点击「额度设置」选择供应商，设置自动刷新间隔和提醒阈值。取消所有选择会停止轮询，退出前端后也不会继续查询。偏好保存在当前 macOS 账户。

首次使用或旧版未启用额度监控时，勾选供应商后才开始查询。旧版已启用监控的用户会沿用原有选择、刷新间隔和提醒偏好。

页面按订阅套餐、账户余额和 Key 限额展示数据。系统按已配置的官方 HTTPS 地址识别账户，同一供应商的多个模型共用一行。用量来自供应商，可能包含其他客户端的消耗。

- 默认每 5 分钟刷新，可改为 15、30、60 分钟。手动刷新和自动刷新共用核心 15 秒缓存。可分别开启套餐 80%/95% 通知和余额低于阈值通知，人民币默认 10 元、美元默认 5 美元。只读查询不改变路由选择。
- [OpenCode Go](https://opencode.ai/docs/console/go/#usage) 使用官方用量接口，支持原有 `/zen/go` 与新版 `/inference/go` 地址。按量付费的 Zen 地址不属于 Go 套餐。
- Command Code 使用[公开客户端实现](https://github.com/getan/golder/blob/v1.6.38/internal/provider/usage.go)中使用的非公开计费接口。上游可能限制访问或改变格式。从 Core 2.0.15 起，直接显示本月剩余 Credits，零余额也会显示。月额度不计算百分比，不参与用量提醒。额外充值余额单独列出。

### 新增供应商和通知

Core 2.0.14 新增以下 8 个预设，2.0.13 仅支持 OpenCode Go、Command Code。只复用供应商已保存的 API Key，不要求填写管理密钥。

| 供应商 | 可查看的数据 | 注意事项 |
|---|---|---|
| [智谱 Coding、Z.AI Coding](https://github.com/zai-org/zcode/blob/aac4755666d09fdcd70272fcf063c077a639015f/docs/bigmodel-coding-plan-usage-quota.md) | 模型的 5 小时和 1 周额度 | 不计工具调用。Core 2.0.16 起兼容智谱 Coding 同时启用同域 Responses 的配置 |
| [Kimi Coding](https://github.com/can1357/oh-my-pi/pull/8616) | 订阅周期的额度 | 采用公开客户端使用的接口，格式可能改变 |
| MiniMax [国内](https://platform.minimax.cn/docs/m-plan/usage-rules.md)、[海外](https://platform.minimax.io/docs/m-plan/usage-rules) | 5 小时及周额度 | 需要 M Plan 订阅密钥，不查询按量付费钱包 |
| [DeepSeek](https://api-docs.deepseek.com/zh-cn/api/get-user-balance/) | 各币种可用总余额、充值余额、赠金 | 按币种单列，不换汇 |
| [Kimi](https://platform.kimi.com/docs/api/balance) | 人民币可用余额、现金、代金券 | 与 Kimi Coding 分开 |
| [OpenRouter](https://openrouter.ai/docs/api_reference/limits) | Key 消费上限和账户余额 | 查询账户余额需要账户级权限，Key 剩余额度只适用于该 Key |

「可用余额低于指定金额时通知我」独立于用量通知，默认关闭。人民币、美元分别设置，初始阈值为 10 元和 5 美元。只比较可用总余额，不把额外充值或 Key 限额当作账户余额。连续低余额时不重复提醒，回升至阈值后再次跌破可重新提醒。

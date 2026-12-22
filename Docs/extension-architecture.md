# 扩展架构与移除说明

本文说明 EZ Switch 内置扩展的分层、运行时契约与移除方式。它面向仓库维护者，不是用户使用指引；用户侧能力见[扩展说明](extensions.md)。

## 进程归属

2.0 的界面进程（`runFrontend()`）与核心进程（`runCore()`）链接同一个 `EZSwitch` 库，所以每个扩展的代码两边都会编入，运行时只在对应进程里被调用：

- 核心：转发与出站策略（出站代理）、CLI 控制套接字与命令执行（本机托管时）、吞吐采样与用量读写（Token 监控）。
- 界面：扩展卡片、`ezs` 链接的安装、连接已有核心时的 CLI 套接字与转发、菜单栏 Token 监控（读取核心每秒推送的快照镜像，自己不采样）。

额度监控（`Extensions/Quota`）通过 `BuiltinExtensions` 单独挂载，可用 `EZSWITCH_DISABLE_QUOTA=1` 排除。前端使用已签名的 `POST /api/v1/subscription-usage` 提交一个远端 UUID。核心重新校验供应商和协议地址，按出站策略查询固定 HTTPS 端点，拒绝重定向，不转发用户自定义头。只返回额度、余额摘要或预定义错误，不回传原始响应。每个账户同一配置版本下 15 秒内复用请求任务。旧核心或移除扩展的构建返回 404。

进程模型见[核心、运行模式与连接](core-2.0.md)。

## 分层

扩展由宿主通用层与具体连接器两层构成，二者职责分离：

- **宿主通用层（主干）**：
  - `Sources/EZSwitch/ExtensionRegistry.swift`：不可变注册表。按 `source` 登记连接器定义，负责该来源的**请求转发**、**模型目录**（`fetchModels`）与**支持协议**（`endpoints`）三类通用查询。就绪不属于注册表，由各 Router 持有。
  - `Sources/EZSwitch/ExtensionRuntime.swift`：通用运行时。持有单一 `revision` 信号，负责扩展的**启动与刷新**；具体连接状态留在各自的扩展面板里。
  - `Sources/EZSwitch/ExtensionConfig.swift`：通用配置与解析。`ProtocolAdapter`、`ExtensionSettings` 提供协议适配身份与可用性判定，不依赖任何具体连接器。
  - 面板入口 `ExtensionPaneEntry` 只声明“标识 + 构造视图”，由宿主统一挂载。
- **具体连接器**：实现请求执行、模型目录、能力声明与自身面板，通过注册表接入宿主。

出站代理是同一套骨架上的另一类单元：**出站能力由通用 `OutboundPolicy` 接口承载**（`.direct` 严格直连 / `.system` 跟随 macOS 系统代理 / `.proxy` 显式代理 / `.invalid` 配置非法），原生 HTTP 转发按候选快照解析出的策略选择可复用的 `URLSession`；非法策略按后端错误处理，**绝不静默退化为直连**。跟随系统代理时不设 `connectionProxyDictionary`，由 CFNetwork 按系统设置（含 PAC 与例外列表）逐连接决定；会话按系统代理快照指纹缓存，设置变化即重建。面板集中在 `Extensions/Proxy`，系统设置读取在主干通用的 `SystemProxy`，策略与传输在 `OutboundPolicy` / `OutboundTransport`。它同样只经 `BuiltinExtensions.swift` 组合，不引用任何具体连接器名称；连接器通过能力位声明是否允许被代理。

## 组合点

`Sources/EZSwitch/BuiltinExtensions.swift` 统一注册具体可选扩展与连接器。

- `connectors`：向 `ExtensionRegistry` 提供连接器定义（当前列表为空，没有内置连接器）；
- `panes`：向设置页提供出站代理、命令行工具、Token 监控等独立卡片。
- `start`：在界面启动时接入 `ExtensionRuntime`。
- `startCore`：核心启动时调用，启动 CLI 控制套接字（若编入）并启动吞吐采样；`startCoreSampling` / `liveThroughput` 是采样与读数入口，未编入 Token 监控时返回 `nil`。
- `startFrontend`：界面启动时调用，只启动界面类扩展（菜单栏 Token 监控）。
- `cliReply` / `forwardCLI`：连接已有核心时，核心通过 `POST /api/v1/cli` 执行命令，界面的 CLI 套接字把请求转发过去。
- `outboundPolicy`（按远端或来源）：转发时解析出站策略，未编入代理扩展时返回 `.direct`。
- `providerRenamed` / `providerRemoved` / `pruneSelections`：供应商改名、删除或外部编辑后，清理扩展按名字保存的选择。
- `outputObserver` / `recordUsage`：把流式输出与用量交给吞吐采样。

除该文件与各扩展自身目录外，主干不出现任何扩展专有名称。

## 目录布局

扩展的实现、状态、专有 UI 与测试集中在一处：

- 出站代理面板：`Sources/EZSwitch/Extensions/Proxy/`（通用策略与传输在主干 `OutboundPolicy.swift`，不属任何连接器）
- `Sources/EZSwitch/Extensions/CLI/` 管理命令行安装、命令执行和控制套接字。客户端单独编译为 `ezs`，随扩展一起裁剪。`extensions.cli.enabled` 缺省为真，兼容旧配置，保存在核心的配置里。
- `Sources/EZSwitch/Extensions/TPS/` 管理核心侧采样（`TPSCore`）与界面侧的菜单栏、弹窗和曲线镜像。核心始终采样；菜单栏是否显示是当前账户的 UserDefaults 偏好 `EZSwitch.tps.menuBarVisible`，不进共享配置。旧配置的 `extensions.tps.enabled`（缺省为假）只在偏好从未设置时迁移一次。宿主仅传递有效事件数量、尝试时间及统计数据。
- 连接器（当前无内置）：约定集中在 `Sources/EZSwitch/Extensions/<连接器>/`，专有测试在 `Tests/EZSwitchTests/Extensions/<连接器>/`

目录按扩展划分，便于整体增删，不需要在主干各文件中散点摘除。

## 构建期可选

`Package.swift` 支持在构建与测试时独立排除可选扩展：

- `EZSWITCH_DISABLE_PROXY=1`：排除 `Extensions/Proxy` 源码与测试，不定义 `EZSWITCH_PROXY_EXTENSION`；通用出站接口保留，组合点返回直连策略，已保存的代理配置原样保留。

- `EZSWITCH_DISABLE_CLI=1` 排除命令行扩展、`ezs` 可执行文件与对应测试。打包时也跳过该文件。
- `EZSWITCH_DISABLE_TPS=1` 排除菜单栏 TPS 扩展、采样与曲线测试。活动列表仍可显示每次请求的两种 TPS。

开关在构建时同时作用于界面与核心两个可执行文件。省略开关时三项都编入应用，可在设置中分别控制运行时开关。

## 移除契约

移除一个可选扩展或连接器时，清理以下入口：

1. 删除其源码/UI 目录与测试目录；
2. 删除 `BuiltinExtensions.swift` 中对应的注册，以及 `Package.swift` 中对应的构建开关与排除项；
3. 若扩展附带辅助程序，删除专有构建脚本、打包与签名步骤、第三方来源文件及相关文档。

移除后主干不再有任何该扩展的字样。可用静态检查核对：

```bash
bash Scripts/check-extension-boundaries.sh
```

该脚本扫描 `Sources/EZSwitch` 与 `Tests/EZSwitchTests` 中所有 `.swift`，将连接器名称与代理扩展的专有类型/配置键限制在各自扩展目录及 `BuiltinExtensions.swift` 组合点，发现泄漏即失败。

## 持久化与兼容契约

扩展是同一 target 内的可选编译单元，配置必须在其缺席时仍可安全读写：

- **来源标识**：远端记录持久化的 `source` 按字符串原样往返。原生 HTTP 上游的来源标识为 `api`，其 JSON 拼写保持不变；任何其它来源字符串（例如曾由某个扩展写入、而当前构建尚未内置的 `source`）既不会被拒绝、也不会被改写，可无损往返。
- **扩展配置**：全部顶层扩展键都以原始 JSON 读写，主干不为任何协议转换保留强类型；出站代理设置（`outboundProxy`：`enabled`、原生 `providerNames`、连接器 `connectorSources`）按通用扩展键读写，未识别字段原样往返；其余未知扩展键以任意 JSON 往返保留，不因该扩展未内置而被丢弃。已移除的 Chat → Responses 转换留下的旧键 `chatToResponses`（以及供应商端点里的 `responsesTransport`）同样安全读取：前者按未知扩展键原样保留、不参与任何路由或可用性判断，后者解码时忽略；连接器注册表禁止复用 `chatToResponses` 作为设置键，避免把旧数据误当作连接器设置。旧配置缺省字段按各自默认值解码；早期版本的 `address`（手填代理地址）已不再参与求值，作为未识别字段原样保留。
- **缺席/移除时保留数据**：未安装或已移除某扩展后，其已加入的供应商/模型、路由绑定与该扩展配置都**保留**，不会被清理或改写。
- **候选不可用**：来源非 `api` 的远端若没有在本构建中注册的连接器（`ExtensionRegistry` 查不到定义），其转发与模型目录都会按不可用处理（`ConnectorUnavailable`），从可用候选中排除并继续走现有 fallback 规则；若没有其他可用候选，则返回现有路由错误。它始终保留自身来源，绝不被当作原生 HTTP 上游执行。缺席或未就绪的扩展候选同理。
- **解码失败保护原文件**：配置初次加载解码失败时**阻断保存**，直到一次成功重载为止；期间不写盘，从而不覆盖磁盘上的原文件。

## 明确未声明

- 扩展没有拆成独立 SwiftPM 模块，也不是第三方动态插件；它们是同一 target 内按构建开关可裁剪的编译单元，通过宿主通用接口接入配置和路由。
- 出站代理只提供「**跟随 macOS 系统代理** + 名单」：不提供手填地址、不为不同来源配置不同代理、不自己解析 PAC 或处理代理认证（全部交给系统）。`OutboundPolicy` / `OutboundTransport` 中仍保留显式代理类型（`http` / `https` / `socks5`）的通用实现，但当前没有任何界面或配置入口会启用它们。
- 不支持第三方扩展安装、热加载或插件市场；扩展本身不引入额外常驻进程，常驻的只有核心。

## 验证

以下命令用于复核分层与可移除性：

```bash
# 1) 静态边界：扩展专有名称只出现在其目录与组合点
bash Scripts/check-extension-boundaries.sh

# 2) 无代理构建与测试：排除代理源码与专有测试的全量编译 + 测试
EZSWITCH_DISABLE_PROXY=1 swift test
EZSWITCH_DISABLE_CLI=1 EZSWITCH_DISABLE_TPS=1 EZSWITCH_DISABLE_PROXY=1 swift test

# 3) 常规构建与测试：含全部扩展
swift test
```

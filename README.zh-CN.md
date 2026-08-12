[English](README.md) | 简体中文

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Docs/assets/quotameter-logo-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="Docs/assets/quotameter-logo-light.png">
    <img src="Docs/assets/quotameter-logo.svg" width="160" alt="QuotaMeter 配额仪表标志">
  </picture>

  <h1>QuotaMeter</h1>
  <p>一款原生 macOS 菜单栏应用，用于跟踪服务提供方配额。</p>

  <p>
    <img alt="macOS 14 或更高版本" src="https://img.shields.io/badge/macOS-14%2B-000000?logo=apple">
    <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white">
    <img alt="SwiftUI" src="https://img.shields.io/badge/UI-SwiftUI-0D96F6">
  </p>
</div>

QuotaMeter 提供持久化的提供方实例管理、安全的凭据录入体验、串行手动刷新、尽力而为的自动刷新、精确阈值提醒，以及只读 WidgetKit 扩展。运行时不依赖第三方库。

## 功能亮点

- 通过 `MenuBarExtra` 和“设置”管理多个提供方实例。
- 使用内置的 DeepSeek、Kimi 预设，或通过 JSONPath-lite 选择器读取通用 HTTPS JSON。
- 支持手动刷新，以及具备确定性重试和冷却策略的持久化自动调度。
- 每个实例可配置一条精确阈值规则，并可选择接收 macOS 通知。
- 只读小组件最多可展示四个选定实例。

## 数据、凭据与兼容性

App Group 中唯一持久化的产品数据文件是 `settings.json`。根据产品决策，M2 API 密钥以带标签的明文 `apiKey` 凭据存储在其中。适配器会遮盖凭据，错误信息绝不包含密钥或响应正文。旧版 Keychain 引用凭据标签仍可兼容解码，但当前适配器不接受它。

QuotaMeter 读取 schema v5，并内置顺序执行的 v1→v2→v3→v4→v5 迁移。迁移会保留旧凭据，并使旧提供方配置保持缺失状态。Schema v2 引入带标签凭据；v3 引入带标签的预设/通用提供方配置；v4 加入每实例仅保留最新值的调度、重试和冷却状态；v5 加入一条可选的类型化阈值规则，以及每实例仅保留最新值的提醒事件/投递状态。v4 中未绑定实例的单个提醒事件会被移除，而非凭空合成。迁移后的实例没有调度截止时间，因此会在启动时安全地进行一次尽力而为的到期补刷，不会伪造历史。

为兼容未来新增字段，未知 JSON 字段会被忽略；未知枚举或配置标签会被拒绝，绝不猜测不受支持的行为。提供方 ID 是规范值：`deepseek.balance`、`kimi.cn.balance`、`kimi.global.balance` 和 `generic.https-json`；在 schema 校验和注册表路由中，它们都必须与带标签配置一致。DeepSeek 会持久化一个快照，其中使用确定性的、含币种限定的指标 ID，例如 `total:CNY` 和 `total:USD`。

提供方 JSON 数字以任意有效的原始 UTF-8 词法形式保留，不经过 `Double` 或 `NSNumber`。38 位有效数字的金额策略仅在把提供方选中的余额转换为 `ExactDecimal` 时应用；无关的大数仍可解析。超出 Decimal 容量的选中值会被拒绝，而非舍入。解析时指数保留原始文本，存储时则规范化为不含指数的十进制字符串。

## 持久化与刷新安全

`QuotaMeterAppCore` 是唯一写入方。写入使用比较并交换（CAS）语义：调用方 revision 必须等于当前文件 revision；URL 作用域锁会在唯一写入进程中串行化合法存储实例；达到 `UInt64.max` 时提交会失败，而非回绕。临时 `.settings.<UUID>.tmp` 文件仅在提交期间存在。应用启动后首次访问存储时，会在持有 URL 锁期间清理全部归属本应用的普通临时文件；后续提交前清理则按文件年龄执行。无关文件、目录和符号链接绝不会被清理。

在 `rename` 前失败时，旧文档仍然可见。`postRenameDurability` 错误表示新文档已经可见，但打开、同步或关闭父目录失败；此时崩溃后的持久性无法确定，调用方必须重新读取并核对，不能盲目重试。

手动刷新把尝试进度保留在任务本地，在存储之外执行网络请求，并且只有当文档 revision 以及提供方/配置/凭据身份均未改变时，才提交成功或失败结果。同一实例的并发刷新会被去重。一个仲裁器会在全局范围内串行化所有手动和自动提供方请求，同时仍使用整文档 CAS。失败会保留最后已知用量；取消不会改变此前持久化的刷新和调度状态。

HTTP 响应通过 `URLSessionDataDelegate` 收集。声明为超限的响应会在接受正文前取消；分块响应会在追加超限数据块前取消。Swift 任务取消只会恰好一次地取消任务和会话。QuotaMeter 会复制调用方的 URLSession 配置，移除 Cookie 与凭据存储以及禁止的附加请求头，并禁用重定向。适配器路由采用失败关闭策略。

## 调度与提醒

自动刷新成功后的固定间隔为 30 分钟。启动、激活和唤醒都会触发过期补刷扫描；启动流程具备幂等性，退出或终止会取消调度任务。

可重试的传输错误、HTTP 429 以及 HTTP 500/502/503/504 使用持久化指数退避：从 60 秒开始，上限 15 分钟，并采用策略内确定的 0.75–1.25 抖动。有效的 `Retry-After` 截止时间会覆盖更短的退避并持久化。授权、配置/安全、配额、响应过大和无效适配器错误会永久阻止自动重试，直到发生手动尝试或配置变更。手动刷新可绕过普通到期时间、退避和永久阻止，但不能绕过仍有效的服务器冷却期，也不能绕过请求/配置安全检查。

新鲜的成功快照会在同一次 CAS 提交中计算类型化精确十进制阈值规则。系统会先认领提醒投递，再提交建议性通知，从而在重新启动后保持至多一次语义。被抑制的活跃事件只有在后续一次新鲜的超阈值观测后才能被认领；仅改变通知权限不会发送现有事件，当仍需新鲜观测时 UI 会明确说明。

QuotaMeter 使用 macOS UserNotifications 提交即时、仅提醒型请求。它会在启动、激活、显示“设置”以及用户明确请求权限后重新查询授权，但绝不会在启动时弹窗：**启用通知…** 是唯一的权限请求操作。应用内 **发送阈值通知** 意图会在设置加载后始终可见，且无论 macOS 权限如何都可独立开关。用户明确授权成功后会启用该意图；拒绝授权时，其持久化值保持真实。如果投递被拒绝、提醒被关闭或权限无法读取，规则仍会保存，UI 会说明投递受阻。**打开系统设置…** 会打开通用“系统设置”应用，并显示手动路径 `系统设置 → 通知 → QuotaMeter`。

每个实例最多支持一条可选的精确阈值规则，可从 **提醒…** 编辑。保存和确认移除时使用编辑器打开时的文档 revision 来确保 CAS 安全；如期间发生变更，必须重新加载，不能覆盖。规则绑定到稳定指标及其最新的类型、币种和单位。百分比接受 0–100 且最多两位小数；金额和计数阈值接受非负精确十进制输入，不使用二进制浮点解析。

活跃提醒会在菜单和设置行中同时显示警告文字与符号。刷新失败，或事件早于两个常规 30 分钟间隔时，会标记为 **上次已知提醒**。规则对应指标不可用时会明确暂停，而非继续计算或重新武装。

## 组件

- `QuotaMeterDomain`：schema v5、带标签的凭据/配置/指标、精确十进制字符串、RFC 3339 编解码、校验、顺序迁移门和仅保留最新值的刷新状态。
- `QuotaMeterAppCore`：唯一写入持久化、CAS 安全的提供方和提醒 CRUD、精确阈值策略、刷新协调、调度/退避、登录时启动核对、有界 HTTP 传输、失败关闭适配器及提供方预设。
- `QuotaMeterWidgetCore`：只读访问 `settings.json`，不提供写入或网络 API。
- `App`：菜单栏与设置 UI、App Group 访问，以及通知/服务管理框架边界。
- `Widget`：为最多四个选定的稳定实例 ID 提供只读时间线。

提供方访问边界明确排除复制 OAuth 凭据、冒充第一方客户端和调用私有用量端点。参见 [ADR 0001：提供方访问边界](Docs/0001-provider-access-boundary.md)。

## 构建与测试

```sh
swift test
xcodebuild -project QuotaMeter.xcodeproj -scheme QuotaMeter -configuration Debug -derivedDataPath .build/Xcode CODE_SIGNING_ALLOWED=NO build
```

这些未签名检查无法验证签名、App Group 配置、登录时启动注册、通知或小组件安装；这些项目仍需之后使用开发者团队进行验证。

### Fork 的签名与 App Group 配置

仓库中签入的是官方默认标识：Team ID `W3XNB8ZJWM`、应用 Bundle ID `win.plutostudio.quotameter`、小组件 Bundle ID `win.plutostudio.quotameter.widget`，以及 Team ID 在前的 macOS App Group `W3XNB8ZJWM.group.com.quotameter.shared`。

Fork 构建者必须将两个 Bundle ID 和 Team ID 替换为自己 Apple Developer 账户中的值，并为该团队创建 Team ID 在前的 App Group。随后，必须在 `Config/App.entitlements`、`Config/Widget.entitlements` 和 `Sources/QuotaMeterDomain/Schema.swift` 中使用完全相同的 App Group 标识。更改标识后，请清理构建目录，必要时删除已安装的旧版本，重新构建应用和小组件两个 target，并检查已签名应用与小组件的 entitlements（例如使用 `codesign -d --entitlements :- <路径>`）。

更改 App Group 标识会选择一个新的容器；旧容器中的现有 `settings.json` 数据不会自动迁移。

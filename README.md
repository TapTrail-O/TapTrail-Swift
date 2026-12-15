# TapTrail Swift SDK

TapTrail 用于记录应用打开、重装、前台使用时长和自定义事件。SDK 支持 **iOS / iPadOS 15、macOS 12、tvOS 15** 及以上，需要 Swift 6 工具链，无第三方依赖。

## 自有 App 使用情况信息收集说明

TapTrail 服务和 SDK 由上海树下小屋网络科技有限公司自主开发和运营。SDK 在公司的自有 App 中记录使用事件，服务端按应用汇总打开次数、活跃设备数和前台使用时长等指标。我们仅用这些信息了解使用情况、改进功能和提升用户体验，不与用户账号、姓名、手机号等个人身份信息关联。

SDK 按应用生成随机客户端标识，用于统计同一客户端的多次使用。iPhone 和 iPad 重装后可能沿用同一标识。接入时请勿在事件名称或属性中写入用户账号、联系方式等身份信息。

## 在 Xcode 中添加 Swift Package

Swift SDK `0.6.1` 使用 `POST /v1/events/batch` 上报。请先将服务端和看板升级到支持 `usage_session` 的版本，再升级 SDK。从 `0.5.0`、`0.5.1` 或 `0.6.0` 升级无需修改初始化代码，沿用原有客户端标识和队列。

1. 选择 **File → Add Package Dependencies**，输入 `https://github.com/TapTrail-O/TapTrail-Swift.git`。
2. 将 **Dependency Rule** 设为 **Exact Version**，填写 `0.6.1`。
3. 将 `TapTrail` 库添加到 App target，提交项目的 `Package.resolved`。

从本地包迁移时，先移除项目中原有的 TapTrail 本地包引用。业务代码仍使用 `import TapTrail`。本地开发时可以直接添加本仓库根目录。

如果通过 `Package.swift` 管理依赖，在包的 `dependencies` 中添加以下声明。

```swift
.package(url: "https://github.com/TapTrail-O/TapTrail-Swift.git", exact: "0.6.1")
```

在使用 SDK 的 target 的 `dependencies` 中添加 `.product(name: "TapTrail", package: "TapTrail-Swift")`。

## 接入

自有 Apple 应用接入后默认开启统计，沿用宿主应用已有的整体隐私流程，不单独弹出 TapTrail 授权提示。首次进入前台时记录一次 `app_open`，以后每个前台周期再记一次。应用内不提供统计开关或手动清除统计缓存的入口。

从 `0.5.1` 起，两种初始化方式的 `enabled` 参数都默认为 `true`。从 `0.5.0` 升级时，可以保留现有的 `enabled: true`。如果应用需要延后采集，请在初始化时显式传入 `enabled: false`。

在看板创建 Apple 应用，勾选实际支持的设备。创建时无需填写 Bundle ID 或业务域名。复制创建结果中的 `endpoint`、`appID` 和 `writeKey`，分别传给下方的同名参数。日活和新增都按应用统计。若同一产品在 iPhone、iPad 上合并统计，创建时勾选两者，两个版本共用同一份配置。

从 Swift SDK 0.4.0 起，SDK 在每次采集请求的 `X-TapTrail-Bundle-ID` 请求头中自动附上当前宿主的 `Bundle.main.bundleIdentifier`，包括重新发送升级前缓存的事件。看板的应用详情可编辑一个或多个 Bundle ID。列表为空时不限制 Bundle ID，绑定后必须匹配其中一个，缺失或不匹配均返回 HTTP 403。绑定前请先升级需要继续上报的客户端，并确认反向代理会转发这个请求头。SDK 不会把它发给 IPinfo。

应用首次激活时在主 actor 创建实例，并让 App 在整个进程生命周期持有它。每个采集地址和 App ID 对应一个实例。

```swift
import Foundation
import TapTrail

@MainActor
func makeAnalytics(endpoint: URL, appID: UUID, writeKey: String) throws -> TapTrail {
    try TapTrail(
        endpoint: endpoint,
        appID: appID,
        writeKey: writeKey,
        appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        enabled: true
    )
}
```

## 上报与升级

`endpoint` 使用看板提供的 HTTPS 采集基地址，例如 `https://collector.example.com/api`。SDK 向该地址下的 `POST /v1/events/batch` 上报，服务端通过 `X-TapTrail-Key` 校验写入 Key 并确定所属应用。路径中不再携带 App ID。

`appID` 仍为必填参数。SDK 继续按 `endpoint` 和 `appID` 隔离本地队列和客户端身份，升级后可沿用原数据。请确保 `writeKey` 与 `appID` 属于同一应用，误用其他应用的有效 Key 可能把缓存事件发到该应用。轮换同一应用的 Key 时，保持 `endpoint` 和 `appID` 不变，释放原实例后再用新 Key 初始化。

从 `server-v0.4.0` 起，服务端仅支持通过写入 Key 识别应用的采集路径。仍使用 Swift SDK `0.4.0` 的应用需要升级到 `0.5.0` 或以上版本。升级前请确认服务端和反向代理支持新路径。SDK 不会回退到旧路径。收到 `404` 时，当前实例会暂停发送，修正服务端或地址后需重新创建实例。

## 多应用共用代码

如果 Mac 版与 Apple TV 版需要各自的报表，分别创建应用，再将对应的 `TapTrailApplication(appID:writeKey:)` 传给以下函数。该示例将 iPhone 和 iPad 合并到同一个应用。只需配置目标设备，SDK 根据 `TapTrailDevice.current` 选择一项，找不到时抛出 `TapTrailError.missingApplication`。

```swift
@MainActor
func makeAnalytics(
    endpoint: URL,
    mobile: TapTrailApplication,
    desktop: TapTrailApplication,
    tv: TapTrailApplication
) throws -> TapTrail {
    try TapTrail(
        endpoint: endpoint,
        applications: [.iphone: mobile, .ipad: mobile, .mac: desktop, .appletv: tv],
        appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        enabled: true
    )
}
```

使用 `apple` Key 时，SDK 自动为事件填写 `iphone`、`ipad`、`mac` 或 `appletv`。Mac Catalyst 和运行在 Mac 上的 iOS 应用归入 `mac`。服务端对未勾选的设备返回单条 `invalid_event`。旧版 `tt_ios_` Key 沿用 `ios` 事件值，原有接入可继续使用。

## 前台使用时长

从 `0.6.0` 起，SDK 在记录 `app_open` 时同时记下起点。iPhone、iPad 和 Apple TV 按应用进入前台到退入后台的时间计算，多个窗口共用一次前台周期。原生 macOS 以应用激活和失去激活为边界。统计覆盖前台停留时间，包括没有操作的时间。

离开前台时，SDK 使用单调时钟计算整毫秒数，向本地队列写入一条 `usage_session`。事件的 `occurred_at` 是本次结束时间，属性只有 `duration_ms`，不足 1 毫秒不记录，单次最多 604800000 毫秒（7 天）。每条事件使用独立的随机事件 ID，重试时沿用该 ID。

SDK 不发送周期心跳。退到后台时取消上传和地区查询，停止发送调度和重试，不向系统申请额外后台运行时间。时长在下次进入前台时随队列补传。强制退出、崩溃或系统提前挂起可能使最后一段无法保存，未再次打开或队列过期也可能使其无法送达。统计仅反映已上报的结束区间。

## 自定义事件和地区统计

需要记录自定义事件时，直接调用 `track`。

```swift
let queued = await analytics.track("export_completed", properties: [
    "format": .string("pdf"),
    "page_count": .number(3),
    "compressed": .boolean(true)
])
```

`track` 返回 `true` 表示事件已持久化到本地队列。事件名和属性名使用小写字母开头的字母、数字和下划线，最长 64 字符。`app_open`、`app_reinstall` 和 `usage_session` 由 SDK 自动记录，`signup` 由业务服务端写入。属性支持字符串、双精度数值、布尔和 `.null`，最多 32 项。属性请排除邮箱、手机号和其他直接识别信息。

首次有前台事件入队时，SDK 从设备请求一次 `https://ipinfo.io/json`。IPinfo 根据请求的公网 IP 返回位置。SDK 仅读取 `country`，将两位国家码写入本次会话各事件的顶层 `country_code`。从 `0.6.1` 起，查询上限由 2 秒延长至 10 秒。查询期间队列照常落盘，查询结束后即可发送，离线、超时或限流时仍可上报事件。如果因退入后台而取消查询，下次回到前台可重新查询。

## iPhone 和 iPad 重装统计

启用采集后，SDK 按应用、采集地址和 App ID 隔离随机 `client_id`。从旧版升级时沿用队列中的 UUID。客户端 UUID、当前安装标记和重装次数写入[仅本机可用的钥匙串](https://developer.apple.com/documentation/security/ksecattraccessibleafterfirstunlockthisdeviceonly)，不通过 iCloud 钥匙串同步。沙盒另存安装标记。钥匙串暂时不可读时，SDK 在下次激活或采集时重试，不会直接另建客户端。

删除应用后重新安装，若钥匙串仍有旧记录且沙盒安装标记已更换，首次进入前台时 SDK 会额外记录一次 `app_reinstall`。`properties.reinstall_count` 为该客户端从 1 开始的累计重装次数。概览按事件发生日统计重装事件条数，同一条事件重试时保持相同的 `event_id`。升级、保留数据的卸载和重新启动不会增加计数。

新增按客户端首次成功上报统计。已成功上报的客户端重装后不会再次计入新增。若首次安装时一直离线，重装后才首次成功上报，新增和重装各计一次，分别归入服务端接收日和重装事件发生日。

[Apple 未承诺删除应用后始终保留钥匙串记录](https://developer.apple.com/forums/thread/36442)。抹机、换机、记录被清除，或旧版从未将 UUID 迁入钥匙串时，无法关联之前的安装。原生 macOS、Mac Catalyst 和 tvOS 仍沿用原先的队列标识。

## 发送与存储

- 初始化或回到前台时恢复待发送队列。已在前台时初始化也会补记本次 `app_open`。原生 macOS 应用按 AppKit 激活周期记录。
- 埋点日志上传成功后，SDK 自动清理已确认的本地记录，保留客户端标识。收到完整回执时，已接收和重复记录均视为成功，服务端明确永久拒绝的记录也移出队列。
- 前台积到 20 条立即尝试发送。低量事件从队首入队起最多等待 15 秒，再按网络与退避状态尝试。后台只保留本地队列。
- `await analytics.flush()` 可在前台主动尝试，最多等待一批、5 秒，遵循已生效的退避。退到后台时停止等待，未确认事件仍保留在队列中。
- 每批最多 100 条和 256 KiB。未得到完整回应时按原 ID 和原载荷重试。网络失败、429 和 5xx 会退避。服务端通过 `Retry-After` 指定的最早重试时间随队列保存，App 重启后仍然生效。413 拆批。永久 HTTP 错误会暂停发送，修正配置后重新创建实例可继续。
- 安装 ID 和队列按采集地址与 App ID 隔离。iOS、iPadOS 和 macOS 使用应用的 `Application Support/TapTrail` 目录。tvOS 使用 `Caches/TapTrail`，系统清理缓存后可能丢失未发送记录并重新生成安装 ID。队列上限为 1,000 条或 2 MiB。
- SDK 在加载队列、加入新事件和发送批次前，清理自发生时起已超过 7 天（168 小时）的待发事件，正在发送的事件除外。应用长期未运行时，过期记录可能留在本机，直到 SDK 下次处理队列。

## 验证

在仓库根目录运行 `swift test`，覆盖设备选择、前台打开与时长结算、后台停止发送、事件校验、持久化、发送调度和回执清理。UIKit 生命周期分支可用 `TapTrail` scheme 在 iPhone、iPad 和 Apple TV 模拟器运行测试。

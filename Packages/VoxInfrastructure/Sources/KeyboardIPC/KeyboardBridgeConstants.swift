import Foundation

/// 键盘扩展与主 App 共享的跨进程常量与边界参数。
public enum KeyboardBridgeConstants {
    /// App Group 标识（主 App 与 VoxPocketKeyboardExtension 共用，禁止在其它位置硬编码）。
    public static let appGroupIdentifier = "group.com.leepepe.voxpocket"

    /// App Group 容器内的子目录名称。
    public static let bridgeDirectoryName = "KeyboardBridge"

    /// 状态快照文件名（主 App -> 键盘）。
    public static let snapshotFileName = "snapshot.json"

    /// 控制指令文件名（键盘 -> 主 App）。
    public static let commandFileName = "command.json"

    /// 当前跨进程协议版本号。
    public static let schemaVersion = 1

    /// 主 App 状态变更 Darwin Notification。
    public static let stateChangedNotificationName = "com.leepepe.voxpocket.keyboard.stateChanged"

    /// 键盘发往主 App 的指令 Darwin Notification。
    public static let commandNotificationName = "com.leepepe.voxpocket.keyboard.command"

    /// 键盘唤起主 App 建立后台保活会话的 URL Scheme。
    public static let urlScheme = "voxpocket"
    public static let keyboardSessionHost = "keyboardSession"

    /// 波形柱数量。
    public static let audioBarCount = 5

    /// 默认主 App 心跳有效窗口（秒）。
    public static let defaultHeartbeatFreshnessWindow: TimeInterval = 8.0

    /// 默认待交付文本有效窗口（秒），超时后自动视为过期并可清理。
    public static let defaultDeliveryTTL: TimeInterval = 120.0

    /// 键盘点击录音时等待主 App ping 响应的默认超时（毫秒）。
    public static let defaultPingTimeoutMilliseconds: UInt64 = 300

    /// 后台保活音频会话默认空闲释放超时（秒，10 分钟）。
    public static let defaultWarmSessionIdleTimeout: TimeInterval = 600.0

    /// 构造拉起主 App 的键盘协同 URL。
    public static func keyboardSessionURL(action: String = "start") -> URL? {
        var components = URLComponents()
        components.scheme = urlScheme
        components.host = keyboardSessionHost
        components.queryItems = [URLQueryItem(name: "action", value: action)]
        return components.url
    }
}

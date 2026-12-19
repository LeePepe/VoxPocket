import Foundation
import CoreModels

/// 键盘语音会话 Deep Link 子动作。
public enum KeyboardSessionAction: String, Sendable, Equatable, Hashable {
    /// 激活后台保活音频会话并立即开始 `.text` 模式语音录入。
    case start
    /// 仅激活/续期后台保活音频会话，等待键盘直接发指令开麦。
    case warm
}

/// Deep Link 动作
///
/// 定义 app 支持的 deep link 操作类型。
/// Widget、Control Center 控件、Shortcuts 与自定义键盘扩展统一通过此枚举触发操作。
public enum DeepLinkAction: Sendable, Equatable {
    /// 开始录音
    case startRecording
    /// 在指定模式下开始录音
    case startRecordingInMode(CaptureMode)
    /// 停止录音
    case stopRecording
    /// 新建会话
    case newSession
    /// 打开指定会话
    case openSession(UUID)
    /// 建立或启动自定义键盘协同语音会话
    case keyboardSession(KeyboardSessionAction)
}

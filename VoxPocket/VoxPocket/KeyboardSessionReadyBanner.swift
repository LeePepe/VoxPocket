#if os(iOS)
import SwiftUI

/// 当用户从自定义语音键盘首次冷启动拉起主 App 建立后台音频保活会话时，在主 App 顶部展示的返回引导横幅。
struct KeyboardSessionReadyBanner: View {
    let isWarmActive: Bool
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(isWarmActive ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(isWarmActive ? "键盘语音会话已开启" : "正在建立键盘语音会话")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                Text("请点左上角返回原 App，在 VoxPocket 键盘直接语音输入")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭键盘会话提示")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8)
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .accessibilityIdentifier("vox.ios.keyboardSessionBanner")
    }
}
#endif

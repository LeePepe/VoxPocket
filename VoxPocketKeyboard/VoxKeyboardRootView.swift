import SwiftUI
import KeyboardIPC

/// 方案 A：极简纯语音面板（紧凑高度 ~248pt，支持深浅色自适应）。
struct VoxKeyboardRootView: View {
    @ObservedObject var viewModel: VoxKeyboardBridgeViewModel

    @State private var showFullAccessHelp = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 10) {
            statusHeaderBar
            voiceHeroStage
            bottomControlRow
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity)
        .frame(height: 248)
        .background(keyboardBackgroundColor)
    }

    // MARK: - Top Status / Preview Strip

    private var statusHeaderBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !viewModel.hasFullAccess {
                fullAccessGuideStrip
            } else {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 7, height: 7)
                    Text(viewModel.statusLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(statusTextColor)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if viewModel.isHostConnected && viewModel.snapshot.phase == .idle {
                        Text("零跳转就绪")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }

                if let preview = viewModel.displayPreviewText {
                    Text(preview)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transition(.opacity)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
        .background(cardSurfaceColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var fullAccessGuideStrip: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Text("请开启「允许完全访问」以启用语音输入")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(showFullAccessHelp ? "收起" : "说明") {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showFullAccessHelp.toggle()
                    }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .buttonStyle(.plain)
            }
            if showFullAccessHelp {
                Text("路径：系统设置 → 通用 → 键盘 → 键盘 → VoxPocket → 允许完全访问")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    // MARK: - Center Pure Voice Stage

    private var voiceHeroStage: some View {
        ZStack {
            HStack(spacing: 0) {
                if viewModel.isRecording || viewModel.isConnectingHost {
                    Button(action: viewModel.handleCancelRecordingTap) {
                        Label("取消", systemImage: "xmark")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(keyCapColor, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("取消录音")
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 18) {
                waveformBarsView
                    .opacity(viewModel.isRecording ? 1.0 : 0.25)

                primaryMicButton

                waveformBarsView
                    .opacity(viewModel.isRecording ? 1.0 : 0.25)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var primaryMicButton: some View {
        Button(action: viewModel.handlePrimaryVoiceButtonTap) {
            ZStack {
                Circle()
                    .fill(primaryButtonFill)
                    .frame(width: 78, height: 78)
                    .shadow(color: primaryButtonFill.opacity(0.28), radius: 10, y: 4)

                if viewModel.isProcessing || viewModel.isConnectingHost {
                    ProgressView()
                        .tint(.white)
                } else {
                    Image(systemName: viewModel.isRecording ? "stop.fill" : "mic.fill")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!viewModel.hasFullAccess || viewModel.isProcessing)
        .opacity(viewModel.hasFullAccess ? 1.0 : 0.45)
        .accessibilityLabel(viewModel.isRecording ? "停止录音并上屏" : "开始语音输入")
    }

    private var waveformBarsView: some View {
        HStack(alignment: .center, spacing: 4) {
            ForEach(0..<KeyboardBridgeConstants.audioBarCount, id: \.self) { index in
                let level = index < viewModel.snapshot.audioBars.count
                    ? viewModel.snapshot.audioBars[index]
                    : 0.0
                Capsule()
                    .fill(viewModel.isRecording ? Color.red.opacity(0.85) : Color.secondary.opacity(0.45))
                    .frame(width: 4, height: max(8, CGFloat(level) * 38 + 8))
                    .animation(.easeOut(duration: 0.1), value: level)
            }
        }
        .frame(height: 46)
    }

    // MARK: - Bottom Utility Control Row

    private var bottomControlRow: some View {
        HStack(spacing: 8) {
            if viewModel.needsInputModeSwitchKey {
                Button(action: viewModel.handleNextKeyboardTap) {
                    Image(systemName: "globe")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(width: 46, height: 42)
                        .background(keyCapColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切换键盘")
            }

            Button(action: viewModel.handleSpaceTap) {
                Text("空格")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 42)
                    .background(keyCapColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("空格")

            backspaceKey

            Button(action: viewModel.handleReturnTap) {
                Text(viewModel.returnKeyLabel)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(minWidth: 68, minHeight: 42, maxHeight: 42)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(viewModel.returnKeyLabel)
        }
    }

    private var backspaceKey: some View {
        Image(systemName: "delete.left")
            .font(.body.weight(.medium))
            .foregroundStyle(.primary)
            .frame(width: 52, height: 42)
            .background(keyCapColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .onTapGesture {
                viewModel.handleDeleteTap()
            }
            .onLongPressGesture(
                minimumDuration: 0.25,
                maximumDistance: 30,
                pressing: { isPressing in
                    if isPressing {
                        viewModel.beginContinuousDelete()
                    } else {
                        viewModel.stopContinuousDelete()
                    }
                },
                perform: {}
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("退格删除")
    }

    // MARK: - Palette

    private var keyboardBackgroundColor: Color {
        colorScheme == .dark
            ? Color(red: 0.11, green: 0.11, blue: 0.12)
            : Color(red: 0.91, green: 0.92, blue: 0.94)
    }

    private var cardSurfaceColor: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.08)
            : Color.white.opacity(0.88)
    }

    private var keyCapColor: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.14)
            : Color.white
    }

    private var primaryButtonFill: Color {
        if viewModel.isRecording {
            return .red
        }
        if viewModel.isProcessing || viewModel.isConnectingHost {
            return Color(red: 0.34, green: 0.56, blue: 0.90)
        }
        return Color.accentColor
    }

    private var statusDotColor: Color {
        if viewModel.justInsertedFeedback {
            return .green
        }
        switch viewModel.snapshot.phase {
        case .listening: return .red
        case .transcribing: return .blue
        case .refining: return .purple
        case .readyToInsert: return .green
        case .error: return .orange
        case .idle: return viewModel.isHostConnected ? .green : .secondary
        }
    }

    private var statusTextColor: Color {
        switch viewModel.snapshot.phase {
        case .error: return .orange
        default: return .secondary
        }
    }
}

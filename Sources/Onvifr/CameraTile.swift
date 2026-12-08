import SwiftUI

/// Одно окно с камерой: видео, название, статус.
struct CameraTile: View {
    let camera: Camera
    @ObservedObject var player: CameraPlayer
    let isFocused: Bool
    var onDoubleTap: () -> Void
    var onEdit: () -> Void

    @State private var hovering = false

    var body: some View {
        ZStack {
            Color.black

            // В демо-режиме вместо потока — нарисованный кадр: подключаться некуда.
            if DemoMode.isEnabled {
                DemoFrame(seed: DemoFrame.seed(for: camera.name))
            } else {
                VideoSurface(layer: player.displayLayer)
                    .opacity(player.isLive ? 1 : 0)
            }

            if !player.isLive && !DemoMode.isEnabled {
                StatusOverlay(status: player.status, detail: player.detail)
            }

            VStack {
                HStack(alignment: .top) {
                    label
                    Spacer()
                    if hovering {
                        Button(action: onEdit) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 12, weight: .medium))
                                .padding(5)
                                .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.white.opacity(0.85))
                        .help("Настройки камеры")
                    }
                }
                Spacer()
                if player.isLive, !player.detail.isEmpty {
                    HStack {
                        Spacer()
                        Text(player.detail)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.7))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 4))
                    }
                }
            }
            .padding(8)
        }
        .clipped()
        .overlay {
            Rectangle()
                .strokeBorder(isFocused ? Color.accentColor.opacity(0.7) : Color.white.opacity(0.06), lineWidth: 1)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onDoubleTap)
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Настройки…", action: onEdit)
            Button(isFocused ? "Показать все камеры" : "Развернуть на всё окно", action: onDoubleTap)
            if let url = URL(string: "http://\(camera.host)/") {
                Button("Открыть веб-интерфейс") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    private var label: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(camera.name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 5))
    }

    private var dotColor: Color {
        if DemoMode.isEnabled { return .green }
        switch player.status {
        case .live: return .green
        case .connecting: return .yellow
        case .failed: return .red
        case .idle: return .gray
        }
    }
}

struct StatusOverlay: View {
    let status: CameraPlayer.Status
    let detail: String

    var body: some View {
        VStack(spacing: 8) {
            switch status {
            case .idle:
                Image(systemName: "video.slash")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(.secondary)
            case .connecting:
                ProgressView()
                    .controlSize(.small)
            case .failed:
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(.orange)
            case .live:
                EmptyView()
            }

            if !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 260)
            }
        }
        .padding(12)
    }
}

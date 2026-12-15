import CorePlayer
import SwiftUI

/// iOS / iPadOS 触摸手势状态与播控 HUD：
/// 支持左滑亮度、右滑音量、横向滑动 Seek 与长按 2x 倍速。
public struct IOSHUDGestureState: Equatable, Sendable {
    public var brightness: Double
    public var volume: Double
    public var isBoost2xActive: Bool
    public var seekPreviewSeconds: Double?

    public init(
        brightness: Double = 0.7,
        volume: Double = 0.7,
        isBoost2xActive: Bool = false,
        seekPreviewSeconds: Double? = nil
    ) {
        self.brightness = brightness
        self.volume = volume
        self.isBoost2xActive = isBoost2xActive
        self.seekPreviewSeconds = seekPreviewSeconds
    }

    public mutating func applyVerticalDrag(deltaY: Double, isLeftHalf: Bool) {
        let delta = -deltaY / 250.0
        if isLeftHalf {
            brightness = max(0.0, min(1.0, brightness + delta))
        } else {
            volume = max(0.0, min(1.0, volume + delta))
        }
    }

    public mutating func applyHorizontalSeek(deltaX: Double, baseTime: Double, duration: Double) {
        let offset = deltaX * 0.4
        let upper = max(duration, 0)
        seekPreviewSeconds = max(0, upper > 0 ? min(baseTime + offset, upper) : baseTime + offset)
    }
}

public struct IOSHUD: View {
    @ObservedObject public var controller: PlayerSessionController
    @ObservedObject public var visibility: HUDVisibilityController
    public var title: String
    public var onDismiss: (() -> Void)?

    @State private var gestureState = IOSHUDGestureState()
    @State private var normalRateBeforeBoost: Float = 1.0
    @State private var dragStartTime: Double = 0

    public init(
        controller: PlayerSessionController,
        visibility: HUDVisibilityController,
        title: String = "",
        onDismiss: (() -> Void)? = nil
    ) {
        self.controller = controller
        self.visibility = visibility
        self.title = title
        self.onDismiss = onDismiss
    }

    public var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        visibility.toggle(isPlaying: controller.state.isPlaying)
                    }
                    #if !os(tvOS)
                    .gesture(
                        DragGesture(minimumDistance: 12)
                            .onChanged { value in
                                if abs(value.translation.width) > abs(value.translation.height) {
                                    if gestureState.seekPreviewSeconds == nil {
                                        dragStartTime = controller.currentTime
                                    }
                                    gestureState.applyHorizontalSeek(
                                        deltaX: value.translation.width,
                                        baseTime: dragStartTime,
                                        duration: controller.duration
                                    )
                                } else {
                                    let isLeft = value.startLocation.x < proxy.size.width / 2
                                    gestureState.applyVerticalDrag(deltaY: value.translation.height * 0.05, isLeftHalf: isLeft)
                                }
                            }
                            .onEnded { _ in
                                if let target = gestureState.seekPreviewSeconds {
                                    controller.seek(to: target, exact: true)
                                    gestureState.seekPreviewSeconds = nil
                                }
                            }
                    )
                    .onLongPressGesture(minimumDuration: 0.35, pressing: { pressing in
                        if pressing {
                            normalRateBeforeBoost = controller.playbackRate
                            gestureState.isBoost2xActive = true
                            controller.setRate(2.0)
                        } else if gestureState.isBoost2xActive {
                            gestureState.isBoost2xActive = false
                            controller.setRate(normalRateBeforeBoost)
                        }
                    }, perform: {})
                    #endif

                if gestureState.isBoost2xActive {
                    Label("2.0x 倍速播放", systemImage: "forward.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .frame(maxHeight: .infinity, alignment: .top)
                        .padding(.top, 24)
                }

                if let preview = gestureState.seekPreviewSeconds {
                    Text(PlaybackTimeFormatter.format(preview))
                        .font(.title3.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                }

                if visibility.isVisible {
                    VStack {
                        HStack {
                            if let onDismiss {
                                Button(action: onDismiss) {
                                    Image(systemName: "chevron.left")
                                        .font(.headline)
                                        .padding(10)
                                        .background(.ultraThinMaterial, in: Circle())
                                }
                                .buttonStyle(.plain)
                            }
                            Text(title)
                                .font(.headline)
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "airplayvideo")
                                .padding(10)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .padding()

                        Spacer()

                        MacHUD(controller: controller, visibility: visibility, title: "")
                    }
                }
            }
        }
    }
}

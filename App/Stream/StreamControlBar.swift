//
//  StreamControlBar.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

import SwiftUI

/// The stream's controls. Lives in a visionOS ornament below the window so it
/// never covers the picture.
struct StreamControlBar: View {
    let isEnded: Bool
    let is3DEnabled: Bool
    let canToggle3D: Bool
    var isStreaming: Bool = true
    @Binding var volume: Double
    @Binding var showStats: Bool
    @Binding var showKeyboard: Bool
    let onDisconnect: () -> Void
    let onToggle3D: () -> Void
    let onShow3DSettings: () -> Void
    let onOpenSettings: () -> Void
    let onToggleMute: () -> Void

    @Bindable private var settings = StreamSettingsStore.shared

    @State private var suppress3DChange = false
    @State private var showWindowPopover = false
    @State private var showHDRPopover = false
    @State private var interactionNonce = 0

    private enum QuickAudioMode: String, CaseIterable, Identifiable {
        case stereo
        case spatial
        case surround

        var id: String { rawValue }

        var title: String {
            switch self {
            case .stereo: return String(localized: "Stereo")
            case .spatial: return String(localized: "Spatial Audio")
            case .surround: return String(localized: "7.1 Surround")
            }
        }

        var symbol: String {
            switch self {
            case .stereo: return "headphones"
            case .spatial: return "person.spatialaudio.fill"
            case .surround: return "speaker.wave.3.fill"
            }
        }
    }

    private var quickAudioMode: QuickAudioMode {
        if settings.audioMode == .surround71 || settings.audioMode == .surround51 {
            return .surround
        }
        return settings.spatialAudio ? .spatial : .stereo
    }

    private func applyQuickAudio(_ mode: QuickAudioMode) {
        switch mode {
        case .stereo:
            settings.audioMode = .stereo
            settings.spatialAudio = false
        case .spatial:
            settings.audioMode = .stereo
            settings.spatialAudio = true
        case .surround:
            settings.audioMode = .surround71
            settings.spatialAudio = false
        }
        // Spatial mixing is live; a channel-layout change takes effect on the
        // next stream.
        MVSetStreamSpatialAudio(settings.spatialAudio)
    }

    private var volumeSymbol: String {
        switch volume {
        case 0: return "speaker.slash.fill"
        case ..<0.34: return "speaker.wave.1.fill"
        case ..<0.67: return "speaker.wave.2.fill"
        default: return "speaker.wave.3.fill"
        }
    }

    var body: some View {
        HStack(spacing: 14) {
            Button(action: onDisconnect) {
                Label(isEnded ? "Close" : "Disconnect", systemImage: "xmark")
            }
            .help("Disconnect. The game keeps running on the host.")

            Divider().frame(height: 26)

            Toggle(isOn: $showKeyboard) {
                Label("Keyboard", systemImage: "keyboard")
            }
            .toggleStyle(.button)
            .help("Show or hide the virtual keyboard.")

            Toggle(isOn: $showStats) {
                Label("Stats", systemImage: "chart.bar.xaxis")
            }
            .toggleStyle(.button)
            .help("Show or hide stream performance stats.")

            Toggle(isOn: $settings.dimSurroundings) {
                Label("Dim Surroundings", systemImage: settings.dimSurroundings ? "moon.fill" : "sun.max")
            }
            .toggleStyle(.button)
            .help("Dim the surrounding passthrough environment to boost HDR contrast.")

            Button {
                showHDRPopover = false
                showWindowPopover.toggle()
            } label: {
                Label("Window", systemImage: "rectangle.roundedtop")
            }
            .help("Adjust screen curvature and window corner radius.")
            .popover(isPresented: $showWindowPopover) {
                StreamWindowSettingsPopover(settings: settings)
            }

            Toggle(isOn: desktop3DBinding) {
                Label("3D", systemImage: "view.3d")
            }
            .toggleStyle(.button)
            .disabled(!canToggle3D)
            .accessibilityLabel("SBS 3D")
            .accessibilityValue(is3DEnabled ? "On" : "Off")
            .help("Show the stream as side-by-side 3D. Long-press for 3D settings.")
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.55).onEnded { _ in
                    interactionNonce += 1
                    suppress3DChange = true
                    onShow3DSettings()
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        suppress3DChange = false
                    }
                }
            )

            Button {
                settings.mouseInputMode = settings.mouseInputMode == .touchpad
                    ? .touchscreenGCMouse
                    : .touchpad
            } label: {
                Label(
                    "Touchpad Mode",
                    systemImage: settings.mouseInputMode == .touchpad
                        ? "cursorarrow.and.square.on.square.dashed"
                        : "hand.tap.fill"
                )
            }
            .accessibilityLabel("Touchpad Mode")
            .accessibilityValue(settings.mouseInputMode == .touchpad ? "On" : "Off")
            .help("Switch between screen touch and whole-screen touchpad.")

            Menu {
                ForEach(QuickAudioMode.allCases) { mode in
                    Button {
                        applyQuickAudio(mode)
                    } label: {
                        Label(
                            mode.title,
                            systemImage: mode == quickAudioMode ? "checkmark" : mode.symbol
                        )
                    }
                }
            } label: {
                Label(quickAudioMode.title, systemImage: quickAudioMode.symbol)
            }
            .help("Spatial Audio applies live; Stereo and 7.1 apply on the next stream.")

            if settings.hdrEnabled {
                Button {
                    showWindowPopover = false
                    showHDRPopover.toggle()
                } label: {
                    Text("HDR")
                        .font(.caption.weight(.semibold))
                        .fixedSize()
                }
                .accessibilityLabel("HDR")
                .help("Adjust HDR brightness, white point, and saturation.")
                .popover(isPresented: $showHDRPopover) {
                    StreamHDRSettingsPopover(settings: settings)
                }
            }

            Divider().frame(height: 26)

            Button(action: onToggleMute) {
                Image(systemName: volumeSymbol)
            }
            .help("Mute or unmute the stream. Other apps aren't affected.")

            Slider(value: $volume, in: 0...1)
                .frame(width: 160)
                .accessibilityLabel("Stream Volume")

            Divider().frame(height: 26)

            Button(action: onOpenSettings) {
                Label("Settings", systemImage: "gearshape")
            }
            .help("Open the stream settings window.")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(12)
        .glassBackgroundEffect()
        .controlBarGazeVisibility(
            isActiveStream: isStreaming && !isEnded,
            isInteracting: showWindowPopover || showHDRPopover,
            interactionTrigger: interactionNonce
        )
        .simultaneousGesture(
            TapGesture().onEnded {
                interactionNonce += 1
            }
        )
        .onChange(of: volume) { _, _ in
            interactionNonce += 1
        }
        .onChange(of: showKeyboard) { _, _ in
            interactionNonce += 1
        }
        .onChange(of: showStats) { _, _ in
            interactionNonce += 1
        }
        .onChange(of: settings.dimSurroundings) { _, _ in
            interactionNonce += 1
        }
        .onChange(of: settings.mouseInputMode) { _, _ in
            interactionNonce += 1
        }
        .onChange(of: settings.hdrEnabled) { _, enabled in
            if !enabled {
                showHDRPopover = false
            }
        }
    }

    private var desktop3DBinding: Binding<Bool> {
        Binding(
            get: { is3DEnabled },
            set: { newValue in
                if suppress3DChange {
                    suppress3DChange = false
                    return
                }
                if newValue != is3DEnabled {
                    onToggle3D()
                }
            }
        )
    }
}

private struct StreamWindowSettingsPopover: View {
    @Bindable var settings: StreamSettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Window", systemImage: "rectangle.roundedtop")
                .font(.headline)

            popoverSliderRow(
                "Screen Curvature",
                value: $settings.screenCurvature,
                range: 0...100,
                step: 1,
                valueText: StreamSettingsStore.screenCurvatureDescription(for: settings.screenCurvature),
                reset: { settings.screenCurvature = StreamSettingsStore.WindowDefault.screenCurvature }
            )

            Divider()

            popoverSliderRow(
                "Window Corner Radius",
                value: $settings.windowCornerRadius,
                range: 0...3,
                step: 0.1,
                valueText: String(format: "%.1f%%", settings.windowCornerRadius),
                reset: { settings.windowCornerRadius = StreamSettingsStore.WindowDefault.cornerRadius }
            )
        }
        .labelStyle(.titleAndIcon)
        .padding(20)
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct StreamHDRSettingsPopover: View {
    @Bindable var settings: StreamSettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("HDR", systemImage: "sparkles")
                .font(.headline)

            popoverSliderRow(
                "HDR Content Brightness",
                value: $settings.hdrHighlightHeadroom,
                range: 1.1...4.0,
                step: 0.1,
                valueText: String(format: "%.1f×", settings.hdrHighlightHeadroom),
                reset: { settings.hdrHighlightHeadroom = StreamSettingsStore.HDRDefault.highlightHeadroom }
            )

            popoverSliderRow(
                "SDR White Point",
                value: $settings.hdrSdrWhiteNits,
                range: 80...480,
                step: 0.1,
                valueText: String(format: "%.1f nit", settings.hdrSdrWhiteNits),
                reset: { settings.hdrSdrWhiteNits = StreamSettingsStore.HDRDefault.sdrWhiteNits }
            )

            popoverSliderRow(
                "SDR Content Brightness",
                value: $settings.hdrSdrBrightness,
                range: 0.25...1.5,
                step: 0.05,
                valueText: String(format: "%.2f×", settings.hdrSdrBrightness),
                reset: { settings.hdrSdrBrightness = StreamSettingsStore.HDRDefault.sdrBrightness }
            )

            popoverSliderRow(
                "HDR & SDR Saturation",
                value: $settings.hdrSaturation,
                range: 0.85...1.15,
                step: 0.01,
                valueText: String(format: "%.2f×", settings.hdrSaturation),
                reset: { settings.hdrSaturation = StreamSettingsStore.HDRDefault.saturation }
            )
        }
        .labelStyle(.titleAndIcon)
        .padding(20)
        .frame(width: 380)
        .fixedSize(horizontal: false, vertical: true)
    }
}

@ViewBuilder
private func popoverSliderRow(
    _ title: LocalizedStringKey,
    value: Binding<Double>,
    range: ClosedRange<Double>,
    step: Double,
    valueText: String,
    reset: @escaping () -> Void
) -> some View {
    VStack(alignment: .leading, spacing: 6) {
        HStack {
            Text(title)
                .font(.subheadline)
            Spacer()
            Text(valueText)
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        HStack(spacing: 10) {
            Slider(value: value, in: range, step: step)
            Button(action: reset) {
                Image(systemName: "arrow.counterclockwise")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("Reset"))
        }
    }
}

private struct ControlBarOpacityHoverEffect: CustomHoverEffect {
    let dimmedOpacity: Double
    let idleDelaySeconds: Double
    let isIdleDimmed: Bool

    func body(content: Content) -> some CustomHoverEffect {
        content
            .hoverEffect { effect, isActive, _ in
                effect.animation(
                    isActive
                        ? .easeOut(duration: 0.2)
                        : .easeInOut(duration: 0.6).delay(idleDelaySeconds)
                ) { content in
                    content.opacity(isActive ? 1.0 : dimmedOpacity)
                }
            }
            .hoverEffectPhaseOverride(isIdleDimmed ? nil : .active)
    }
}

private struct ControlBarGazeVisibilityModifier: ViewModifier {
    let isActiveStream: Bool
    let isInteracting: Bool
    let interactionTrigger: Int
    let dimmedOpacity: Double
    let idleDelaySeconds: Double

    @State private var isIdleDimmed = false
    @State private var idleTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .hoverEffect(
                ControlBarOpacityHoverEffect(
                    dimmedOpacity: dimmedOpacity,
                    idleDelaySeconds: idleDelaySeconds,
                    isIdleDimmed: isIdleDimmed
                )
            )
            .onAppear {
                scheduleIdleDimIfNeeded()
            }
            .onDisappear {
                idleTask?.cancel()
                idleTask = nil
            }
            .onChange(of: isActiveStream) { _, _ in
                scheduleIdleDimIfNeeded()
            }
            .onChange(of: isInteracting) { _, _ in
                scheduleIdleDimIfNeeded()
            }
            .onChange(of: interactionTrigger) { _, _ in
                scheduleIdleDimIfNeeded()
            }
    }

    private func scheduleIdleDimIfNeeded() {
        idleTask?.cancel()
        idleTask = nil
        if isIdleDimmed {
            withAnimation(.easeOut(duration: 0.2)) {
                isIdleDimmed = false
            }
        }
        guard isActiveStream, !isInteracting else { return }
        idleTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(idleDelaySeconds))
            guard !Task.isCancelled, isActiveStream, !isInteracting else { return }
            withAnimation(.easeInOut(duration: 0.6)) {
                isIdleDimmed = true
            }
        }
    }
}

extension View {
    func controlBarGazeVisibility(
        isActiveStream: Bool = true,
        isInteracting: Bool = false,
        interactionTrigger: Int = 0,
        dimmedOpacity: Double = 0.25,
        idleDelaySeconds: Double = 5.0
    ) -> some View {
        modifier(
            ControlBarGazeVisibilityModifier(
                isActiveStream: isActiveStream,
                isInteracting: isInteracting,
                interactionTrigger: interactionTrigger,
                dimmedOpacity: dimmedOpacity,
                idleDelaySeconds: idleDelaySeconds
            )
        )
    }
}

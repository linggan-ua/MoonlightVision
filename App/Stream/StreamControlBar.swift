//
//  StreamControlBar.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

import SwiftUI

/// Active inline popover panel when `StreamControlBar` runs inside an
/// `ImmersiveSpace` (where SwiftUI `.popover` / `Menu` cannot spawn windows).
enum ImmersiveControlPanel: Equatable {
    case window
    case hdr
    case audio
}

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
    var onEnterCinemaPlayer: (() -> Void)? = nil
    var isImmersiveScreenActive: Bool = false
    var onToggleImmersiveScreen: (() -> Void)? = nil
    var immersivePanel: Binding<ImmersiveControlPanel?>? = nil
    var isSBSConfirmVisible: Bool = false
    var revealNonce: Int = 0

    @Environment(\.physicalMetrics) private var physicalMetrics
    @Bindable private var settings = StreamSettingsStore.shared

    private var ornamentGap: CGFloat {
        physicalMetrics.convert(0.5, from: .centimeters)
    }

    @State private var suppress3DChange = false
    @State private var showWindowPopover = false
    @State private var showHDRPopover = false
    @State private var interactionNonce = 0
    @State private var buttonCenters: [String: CGFloat] = [:]
    @State private var barWidth: CGFloat = 0
    @Namespace private var tooltipNamespace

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

    private var disconnectTooltip: LocalizedStringKey {
        isEnded ? "Close stream window" : "Disconnect (game keeps running on host)"
    }

    private var keyboardTooltip: LocalizedStringKey {
        showKeyboard ? "Close virtual keyboard" : "Open virtual keyboard"
    }

    private var statsTooltip: LocalizedStringKey {
        showStats ? "Hide stream performance stats" : "Show stream performance stats"
    }

    private var dimSurroundingsTooltip: LocalizedStringKey {
        settings.dimSurroundings ? "Restore surroundings brightness" : "Dim surroundings"
    }

    private var muteTooltip: LocalizedStringKey {
        volume == 0 ? "Unmute stream" : "Mute stream"
    }

    private var immersiveScreenTooltip: LocalizedStringKey {
        isImmersiveScreenActive
            ? "Return to normal stream window"
            : "Immersive Space Mode"
    }

    private var inputModeLabel: LocalizedStringKey {
        settings.mouseInputMode == .touchpad ? "Touchpad Mode" : "Touch Mode"
    }

    private func tooltipX(for id: String) -> CGFloat {
        let center = buttonCenters[id] ?? (barWidth * 0.5)
        guard barWidth > 220 else { return center }
        return min(max(center, 110), barWidth - 110)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Tooltip row sits above the control bar and floats over the bottom
            // edge of the stream window (UIHostingOrnament aligns to `.controlBarTop`),
            // keeping both the window-to-bar gap and the system drag bar unchanged.
            ZStack {
                GazeTooltipPill(disconnectTooltip, id: "disconnect", in: tooltipNamespace, x: tooltipX(for: "disconnect"))
                GazeTooltipPill(keyboardTooltip, id: "keyboard", in: tooltipNamespace, x: tooltipX(for: "keyboard"))
                GazeTooltipPill(statsTooltip, id: "stats", in: tooltipNamespace, x: tooltipX(for: "stats"))
                GazeTooltipPill(dimSurroundingsTooltip, id: "dim", in: tooltipNamespace, x: tooltipX(for: "dim"))
                GazeTooltipPill("Adjust screen curvature and window corner radius", id: "window", in: tooltipNamespace, x: tooltipX(for: "window"))
                if onEnterCinemaPlayer != nil {
                    GazeTooltipPill("Switch to system player to use the stream in Apple Environments", id: "cinema", in: tooltipNamespace, x: tooltipX(for: "cinema"))
                }
                if onToggleImmersiveScreen != nil {
                    GazeTooltipPill(immersiveScreenTooltip, id: "immersive", in: tooltipNamespace, x: tooltipX(for: "immersive"))
                }
                GazeTooltipPill("Enable real-time 2D-to-3D or switch to SBS mode, long-press for 3D settings", id: "sbs3d", in: tooltipNamespace, x: tooltipX(for: "sbs3d"))
                GazeTooltipPill(inputModeLabel, id: "touchpad", in: tooltipNamespace, x: tooltipX(for: "touchpad"))
                GazeTooltipPill("Spatial Audio applies live; Stereo and 7.1 apply on next stream", id: "audio", in: tooltipNamespace, x: tooltipX(for: "audio"))
                if settings.hdrEnabled {
                    GazeTooltipPill("Adjust HDR brightness, white point, and saturation", id: "hdr", in: tooltipNamespace, x: tooltipX(for: "hdr"))
                }
                GazeTooltipPill(muteTooltip, id: "mute", in: tooltipNamespace, x: tooltipX(for: "mute"))
                GazeTooltipPill("Open stream settings", id: "settings", in: tooltipNamespace, x: tooltipX(for: "settings"))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 32)

            HStack(spacing: 14) {
                Button(action: onDisconnect) {
                    Label(isEnded ? "Close" : "Disconnect", systemImage: "xmark")
                }
                .help(disconnectTooltip)
                .gazeTooltipTarget(id: "disconnect", in: tooltipNamespace, centers: $buttonCenters)

                Divider().frame(height: 26)

                Toggle(isOn: $showKeyboard) {
                    Label("Keyboard", systemImage: "keyboard")
                }
                .toggleStyle(.button)
                .help(keyboardTooltip)
                .gazeTooltipTarget(id: "keyboard", in: tooltipNamespace, centers: $buttonCenters)

                Toggle(isOn: $showStats) {
                    Label("Stats", systemImage: "chart.bar.xaxis")
                }
                .toggleStyle(.button)
                .help(statsTooltip)
                .gazeTooltipTarget(id: "stats", in: tooltipNamespace, centers: $buttonCenters)

                Toggle(isOn: $settings.dimSurroundings) {
                    Label("Dim Surroundings", systemImage: settings.dimSurroundings ? "moon.fill" : "moon")
                }
                .toggleStyle(.button)
                .help(dimSurroundingsTooltip)
                .gazeTooltipTarget(id: "dim", in: tooltipNamespace, centers: $buttonCenters)

                Button {
                    if let immersivePanel {
                        immersivePanel.wrappedValue = immersivePanel.wrappedValue == .window ? nil : .window
                    } else {
                        showHDRPopover = false
                        showWindowPopover.toggle()
                    }
                } label: {
                    Label("Window", systemImage: "rectangle.roundedtop")
                }
                .help("Adjust screen curvature and window corner radius")
                .gazeTooltipTarget(id: "window", in: tooltipNamespace, centers: $buttonCenters)
                .popover(isPresented: Binding(
                    get: { !isImmersiveScreenActive && showWindowPopover },
                    set: { if !isImmersiveScreenActive { showWindowPopover = $0 } }
                )) {
                    StreamWindowSettingsPopover(settings: settings)
                }

                if let onEnterCinemaPlayer {
                    Button(action: onEnterCinemaPlayer) {
                        Label("Apple Environment", systemImage: "sparkles.tv")
                    }
                    .disabled(!isStreaming || isEnded)
                    .help("Switch to system player to use the stream in Apple Environments")
                    .gazeTooltipTarget(id: "cinema", in: tooltipNamespace, centers: $buttonCenters)
                }

                if let onToggleImmersiveScreen {
                    Button(action: onToggleImmersiveScreen) {
                        Label(
                            isImmersiveScreenActive ? "Return to Window" : "Immersive Space Mode",
                            systemImage: isImmersiveScreenActive ? "vision.pro.fill" : "vision.pro"
                        )
                    }
                    .disabled(!isStreaming || isEnded)
                    .help(immersiveScreenTooltip)
                    .gazeTooltipTarget(id: "immersive", in: tooltipNamespace, centers: $buttonCenters)
                }

                Toggle(isOn: desktop3DBinding) {
                    Label("3D", systemImage: "view.3d")
                }
                .toggleStyle(.button)
                .disabled(!canToggle3D)
                .accessibilityLabel("SBS 3D")
                .accessibilityValue(is3DEnabled ? "On" : "Off")
                .help("Enable real-time 2D-to-3D or switch to SBS mode, long-press for 3D settings")
                .gazeTooltipTarget(id: "sbs3d", in: tooltipNamespace, centers: $buttonCenters)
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
                        inputModeLabel,
                        systemImage: settings.mouseInputMode == .touchpad
                            ? "cursorarrow.and.square.on.square.dashed"
                            : "hand.tap.fill"
                    )
                }
                .accessibilityLabel(inputModeLabel)
                .accessibilityValue(settings.mouseInputMode == .touchpad ? "On" : "Off")
                .help(inputModeLabel)
                .gazeTooltipTarget(id: "touchpad", in: tooltipNamespace, centers: $buttonCenters)

                if let immersivePanel {
                    Button {
                        immersivePanel.wrappedValue = immersivePanel.wrappedValue == .audio ? nil : .audio
                    } label: {
                        Label(quickAudioMode.title, systemImage: quickAudioMode.symbol)
                    }
                    .help("Spatial Audio applies live; Stereo and 7.1 apply on next stream")
                    .gazeTooltipTarget(id: "audio", in: tooltipNamespace, centers: $buttonCenters)
                } else {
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
                    .help("Spatial Audio applies live; Stereo and 7.1 apply on next stream")
                    .gazeTooltipTarget(id: "audio", in: tooltipNamespace, centers: $buttonCenters)
                }

                if settings.hdrEnabled {
                    Button {
                        if let immersivePanel {
                            immersivePanel.wrappedValue = immersivePanel.wrappedValue == .hdr ? nil : .hdr
                        } else {
                            showWindowPopover = false
                            showHDRPopover.toggle()
                        }
                    } label: {
                        Text("HDR")
                            .font(.caption.weight(.semibold))
                            .fixedSize()
                    }
                    .accessibilityLabel("HDR")
                    .help("Adjust HDR brightness, white point, and saturation")
                    .gazeTooltipTarget(id: "hdr", in: tooltipNamespace, centers: $buttonCenters)
                    .popover(isPresented: Binding(
                        get: { !isImmersiveScreenActive && showHDRPopover },
                        set: { if !isImmersiveScreenActive { showHDRPopover = $0 } }
                    )) {
                        StreamHDRSettingsPopover(settings: settings)
                    }
                }

                Divider().frame(height: 26)

                Button(action: onToggleMute) {
                    Image(systemName: volumeSymbol)
                }
                .help(muteTooltip)
                .gazeTooltipTarget(id: "mute", in: tooltipNamespace, centers: $buttonCenters)

                Slider(value: $volume, in: 0...1)
                    .frame(width: 160)
                    .accessibilityLabel("Stream Volume")

                Divider().frame(height: 26)

                Button(action: onOpenSettings) {
                    Label("Settings", systemImage: "gearshape")
                }
                .help("Open stream settings")
                .gazeTooltipTarget(id: "settings", in: tooltipNamespace, centers: $buttonCenters)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(.horizontal, isImmersiveScreenActive ? 16 : 12)
            .padding(.vertical, 12)
            .glassBackgroundEffect(in: Capsule())
            .controlBarGazeVisibility(
                isActiveStream: isStreaming && !isEnded,
                isInteracting: showWindowPopover || showHDRPopover || immersivePanel?.wrappedValue != nil || isSBSConfirmVisible,
                interactionTrigger: interactionNonce &+ revealNonce,
                dimmedOpacity: settings.autoHideControls ? 0.0 : 0.25,
                idleDelaySeconds: settings.autoHideControls ? settings.autoHideControlsDelay : 5.0
            )
            .padding(.top, isImmersiveScreenActive ? 0 : ornamentGap)
            .alignmentGuide(.controlBarTop) { $0[.top] }
        }
        .coordinateSpace(name: "StreamControlBarSpace")
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            barWidth = width
        }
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

struct StreamWindowSettingsPopover: View {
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

struct StreamHDRSettingsPopover: View {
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

/// Standalone frosted-glass panel rendered in its own RealityKit `Attachment`
/// below the top immersive capsule bar, protruding forward in Z so the curved
/// screen never clips it and the top capsule bar never shifts.
struct ImmersiveControlPanelView: View {
    @Binding var activePanel: ImmersiveControlPanel?
    @Bindable private var settings = StreamSettingsStore.shared

    private var currentAudioMode: (title: String, symbol: String, id: String) {
        if settings.audioMode == .surround71 || settings.audioMode == .surround51 {
            return (String(localized: "7.1 Surround"), "speaker.wave.3.fill", "surround")
        }
        if settings.spatialAudio {
            if settings.spatialAudioFollowsScreen {
                return (String(localized: "Spatial Audio (Window)"), "person.spatialaudio.fill", "spatialWindow")
            }
            return (String(localized: "Spatial Audio (Fixed)"), "person.spatialaudio.fill", "spatialFixed")
        }
        return (String(localized: "Stereo"), "headphones", "stereo")
    }

    var body: some View {
        Group {
            if let panel = activePanel {
                ZStack(alignment: .topTrailing) {
                    panelBody(panel)
                    Button {
                        activePanel = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.borderless)
                    .padding(12)
                }
                .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            } else {
                Color.clear.frame(width: 1, height: 1)
            }
        }
        .onChange(of: settings.hdrEnabled) { _, enabled in
            if !enabled, activePanel == .hdr {
                activePanel = nil
            }
        }
    }

    @ViewBuilder
    private func panelBody(_ panel: ImmersiveControlPanel) -> some View {
        switch panel {
        case .window:
            StreamWindowSettingsPopover(settings: settings)
        case .hdr:
            StreamHDRSettingsPopover(settings: settings)
        case .audio:
            VStack(alignment: .leading, spacing: 10) {
                Label("Audio Mode", systemImage: currentAudioMode.symbol)
                    .font(.headline)
                audioButton(title: String(localized: "Stereo"), symbol: "headphones", id: "stereo") {
                    settings.audioMode = .stereo
                    settings.spatialAudio = false
                    MVSetStreamSpatialAudio(false)
                }
                audioButton(title: String(localized: "Spatial Audio (Fixed)"), symbol: "person.spatialaudio.fill", id: "spatialFixed") {
                    settings.audioMode = .stereo
                    settings.spatialAudio = true
                    settings.spatialAudioFollowsScreen = false
                    MVSetStreamSpatialAudio(true)
                }
                audioButton(title: String(localized: "Spatial Audio (Window)"), symbol: "person.spatialaudio.fill", id: "spatialWindow") {
                    settings.audioMode = .stereo
                    settings.spatialAudio = true
                    settings.spatialAudioFollowsScreen = true
                    MVSetStreamSpatialAudio(true)
                }
                audioButton(title: String(localized: "7.1 Surround"), symbol: "speaker.wave.3.fill", id: "surround") {
                    settings.audioMode = .surround71
                    settings.spatialAudio = false
                    MVSetStreamSpatialAudio(false)
                }
            }
            .labelStyle(.titleAndIcon)
            .padding(20)
            .frame(width: 280)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func audioButton(
        title: String,
        symbol: String,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            action()
            activePanel = nil
        } label: {
            HStack {
                Label(title, systemImage: symbol)
                Spacer()
                if currentAudioMode.id == id {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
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
            .onChange(of: dimmedOpacity) { _, _ in
                scheduleIdleDimIfNeeded()
            }
            .onChange(of: idleDelaySeconds) { _, _ in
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
        // Hold `.active` just long enough for the fade-in to commit, then hand
        // control back to the render-server hover effect so gazing at the bar
        // keeps it visible indefinitely and looking away starts the exact
        // `idleDelaySeconds` countdown.
        idleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, isActiveStream, !isInteracting else { return }
            isIdleDimmed = true
        }
    }
}

extension VerticalAlignment {
    private enum ControlBarTopAnchor: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat {
            context[.top]
        }
    }

    static let controlBarTop = VerticalAlignment(ControlBarTopAnchor.self)
}

private struct GazeTooltipPill: View {
    let text: LocalizedStringKey
    let id: String
    let namespace: Namespace.ID
    let x: CGFloat
    var showDelay: Double = 0.4

    init(_ text: LocalizedStringKey, id: String, in namespace: Namespace.ID, x: CGFloat, showDelay: Double = 0.4) {
        self.text = text
        self.id = id
        self.namespace = namespace
        self.x = x
        self.showDelay = showDelay
    }

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(.white)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.black.opacity(0.42), in: Capsule())
            .glassBackgroundEffect(in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(.white.opacity(0.24), lineWidth: 0.75)
            }
            .hoverEffect(
                in: HoverEffectGroup(id: id, in: namespace, behavior: .preservesGroup)
            ) { effect, isActive, _ in
                effect.animation(
                    isActive
                        ? .easeOut(duration: 0.16).delay(showDelay)
                        : .easeOut(duration: 0.16).delay(0.25)
                ) { content in
                    content
                        .opacity(isActive ? 1.0 : 0.0)
                        .scaleEffect(isActive ? 1.0 : 0.94, anchor: .bottom)
                }
            }
            .position(x: x, y: 20)
    }
}

extension View {
    func gazeTooltipTarget(
        id: String,
        in namespace: Namespace.ID,
        centers: Binding<[String: CGFloat]>
    ) -> some View {
        self
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.frame(in: .named("StreamControlBarSpace")).midX
            } action: { midX in
                if abs((centers.wrappedValue[id] ?? -1) - midX) > 0.5 {
                    centers.wrappedValue[id] = midX
                }
            }
            .hoverEffect(
                in: HoverEffectGroup(id: id, in: namespace, behavior: .activatesGroup)
            ) { effect, _, _ in
                effect
            }
    }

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

//
//  StreamWindowRootView.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

import SwiftUI
import UIKit

/// Holds synchronous modal-presentation state so `.onDisappear` can ignore
/// the transient UIKit disappear triggered by presenting a `.fullScreen` modal.
@MainActor
private final class StreamModalPresentationState {
    var isPresented = false
}

/// Root of the dedicated stream window. If the window is restored without a
/// live session, it closes itself instead of leaving an empty window behind.
struct StreamWindowRootView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.scenePhase) private var scenePhase
    @Bindable private var settings = StreamSettingsStore.shared
    @State private var presentation = StreamPresentation.shared

    @State private var windowScene: UIWindowScene?
    @State private var appliedInitialSize = false
    @State private var lastWindowSize: CGSize?
    @State private var modalState = StreamModalPresentationState()

    private var streamAspect: Double {
        if let session = presentation.session {
            return session.streamAspect
        }
        return Double(settings.resolution.width) / Double(settings.resolution.height)
    }

    var body: some View {
        Group {
            if let model = presentation.session {
                if appliedInitialSize {
                    CurvedModalPresentationHost(
                        waitForContentReady: false,
                        onPresentationChange: { isPresented in
                            modalState.isPresented = isPresented
                        },
                        onDismantle: {
                            cleanupSession(for: model)
                        },
                        topOrnament: {
                            WindowStreamTopOrnamentHost(
                                model: model,
                                onExit: { exitStream(for: model) },
                                onOpenSettings: { openWindow(id: "stream-settings-window") },
                                onOpen3DSettings: { openWindow(id: "stream-3d-settings") },
                                onSetKeyboardVisible: { visible in
                                    if visible {
                                        openWindow(id: "stream-keyboard")
                                    } else {
                                        dismissWindow(id: "stream-keyboard")
                                    }
                                },
                                onEnterCinemaPlayer: {
                                    model.setLiveCinemaDockActive(!model.isLiveCinemaDockActive)
                                },
                                onToggleImmersiveScreen: {
                                    Task { @MainActor in
                                        guard !presentation.isImmersiveModeActive else { return }
                                        presentation.isImmersiveModeActive = true
                                        let result = await openImmersiveSpace(id: "stream-immersive")
                                        if case .opened = result {
                                            StreamKeyboardWindowState.shared.wantsKeyboard = false
                                            dismissWindow(id: "stream-keyboard")
                                            dismissWindow(id: "stream")
                                            dismissWindow(id: "main")
                                        } else {
                                            presentation.isImmersiveModeActive = false
                                        }
                                    }
                                }
                            )
                        },
                        bottomOrnament: {
                            WindowStreamBottomOrnamentHost(
                                model: model,
                                onExit: { exitStream(for: model) },
                                onOpenSettings: { openWindow(id: "stream-settings-window") },
                                onOpen3DSettings: { openWindow(id: "stream-3d-settings") },
                                onSetKeyboardVisible: { visible in
                                    if visible {
                                        openWindow(id: "stream-keyboard")
                                    } else {
                                        dismissWindow(id: "stream-keyboard")
                                    }
                                },
                                onEnterCinemaPlayer: {
                                    model.setLiveCinemaDockActive(!model.isLiveCinemaDockActive)
                                },
                                onToggleImmersiveScreen: {
                                    Task { @MainActor in
                                        guard !presentation.isImmersiveModeActive else { return }
                                        presentation.isImmersiveModeActive = true
                                        let result = await openImmersiveSpace(id: "stream-immersive")
                                        if case .opened = result {
                                            StreamKeyboardWindowState.shared.wantsKeyboard = false
                                            dismissWindow(id: "stream-keyboard")
                                            dismissWindow(id: "stream")
                                            dismissWindow(id: "main")
                                        } else {
                                            presentation.isImmersiveModeActive = false
                                        }
                                    }
                                }
                            )
                        }
                    ) { _ in
                        GeometryReader { proxy in
                            StreamWindowView(
                                model: model,
                                onExit: {
                                    exitStream(for: model)
                                },
                                onOpen3DSettings: {
                                    openWindow(id: "stream-3d-settings")
                                },
                                onDismissSettings: {
                                    dismissWindow(id: "stream-settings-window")
                                }
                            )
                            .onAppear { lastWindowSize = proxy.size }
                            .onChange(of: proxy.size) { _, size in
                                lastWindowSize = size
                            }
                        }
                    }
                    .id(ObjectIdentifier(model))
                } else {
                    Color.black.ignoresSafeArea()
                }
            } else {
                Color.black
                    .ignoresSafeArea()
                    .onAppear {
                        dismissWindow(id: "stream")
                    }
            }
        }
        .background(WindowSceneReader { scene in
            if let scene {
                windowScene = scene
                applyInitialWindowSizeIfNeeded()
                syncBackgroundState(for: scene)
            }
        })
        .onAppear {
            applyInitialWindowSizeIfNeeded()
            syncBackgroundState(for: windowScene)
        }
        .onChange(of: presentation.session == nil) { _, _ in
            applyInitialWindowSizeIfNeeded()
            syncBackgroundState(for: windowScene)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                rememberWindowSize()
            }
        }
        .onChange(of: settings.resolution) { _, _ in
            // Preserve the current width when the stream aspect changes.
            windowScene?.lockStreamAspect(streamAspect, preferredSize: nil)
        }
        .onChange(of: presentation.session?.videoMode) { _, _ in
            // 3D shows one eye's half of a 32:9 frame, so the window becomes 16:9.
            windowScene?.lockStreamAspect(streamAspect, preferredSize: nil)
        }
        .onChange(of: settings.packedSBSInput) { _, _ in
            // The packed assertion changes whether a wide frame is one eye.
            windowScene?.lockStreamAspect(streamAspect, preferredSize: nil)
        }
        .onChange(of: settings.sbsOnly) { _, _ in
            // Switching between 32:9 2D→3D and 32:9 Full-SBS changes the aspect.
            windowScene?.lockStreamAspect(streamAspect, preferredSize: nil)
        }
        .onDisappear {
            guard !modalState.isPresented else { return }
            cleanupSession()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.didEnterBackgroundNotification)) { notification in
            guard let scene = notification.object as? UIWindowScene,
                  scene === windowScene else { return }
            rememberWindowSize()
            guard !presentation.isImmersiveModeActive else { return }
            presentation.session?.setBackgrounded(true)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.willEnterForegroundNotification)) { notification in
            guard let scene = notification.object as? UIWindowScene,
                  scene === windowScene else { return }
            presentation.session?.setBackgrounded(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.didActivateNotification)) { notification in
            guard let scene = notification.object as? UIWindowScene,
                  scene === windowScene else { return }
            presentation.session?.setBackgrounded(false)
            presentation.session?.scheduleReconnectAfterBackgroundIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)) { notification in
            guard let disconnected = notification.object as? UIWindowScene,
                  disconnected === windowScene else { return }
            cleanupSession()
        }
    }

    private func syncBackgroundState(for scene: UIWindowScene?) {
        guard let scene, !presentation.isImmersiveModeActive else { return }
        presentation.session?.setBackgrounded(
            StreamSessionModel.isBackgrounded(for: scene.activationState)
        )
    }

    private func cleanupSession(for model: StreamSessionModel? = nil) {
        guard !presentation.isImmersiveModeActive else { return }
        if let model, presentation.session !== model {
            return
        }
        rememberWindowSize()
        StreamKeyboardWindowState.shared.wantsKeyboard = false
        dismissWindow(id: "stream-keyboard")
        presentation.close()
    }

    private func exitStream(for model: StreamSessionModel) {
        openWindow(id: "main")
        cleanupSession(for: model)
        dismissWindow(id: "stream")
    }

    /// Apply the remembered size as soon as the scene exists and before the
    /// stream view is created. The stream therefore starts in the final
    /// window, instead of being resized after the connection succeeds.
    private func applyInitialWindowSizeIfNeeded() {
        guard !appliedInitialSize,
              presentation.session != nil,
              let scene = windowScene else { return }
        scene.lockStreamAspect(
            streamAspect,
            preferredSize: StreamWindowSizeStore.savedSize
        )
        appliedInitialSize = true
    }

    private func rememberWindowSize() {
        guard let lastWindowSize else { return }
        StreamWindowSizeStore.save(lastWindowSize)
    }
}

/// The stream's settings panel, in its own auxiliary window. It shares the
/// active stream session so the HDR calibration button still works.
/// Nothing here can reconnect the stream, so it watches the restart-only
/// settings against a baseline and asks the stream window to offer the restart
/// — as soon as one changes, and again on close if none was offered yet.
struct StreamSettingsWindowView: View {
    @Environment(\.dismissWindow) private var dismissWindow
    @Bindable private var presentation = StreamPresentation.shared
    @State private var restartBaseline: StreamRestartSettings?
    /// One offer per panel session: the stream window owns the prompt, and
    /// asking again on every further tweak would keep re-presenting it.
    @State private var reportedRestart = false

    private var currentRestartSettings: StreamRestartSettings {
        StreamRestartSettings()
    }

    var body: some View {
        Group {
            if let model = presentation.session {
                SettingsView(
                    showsDoneButton: false,
                    onCalibrateHDRWhite: { model.calibrateHDRWhite() }
                )
            } else {
                SettingsView(showsDoneButton: false)
            }
        }
        .onAppear {
            restartBaseline = StreamRestartSettings()
            reportedRestart = false
        }
        .onChange(of: currentRestartSettings) { _, latest in
            // Report immediately so the prompt can appear while this panel is
            // still open; the stream window closes the panel when restarting.
            guard !reportedRestart,
                  let baseline = restartBaseline,
                  latest != baseline else { return }
            reportedRestart = true
            presentation.requestRestart()
        }
        .onDisappear {
            // Read before clearing: the baseline is only consumed once.
            let baseline = restartBaseline
            restartBaseline = nil
            guard !reportedRestart,
                  let baseline,
                  presentation.session != nil,
                  StreamRestartSettings() != baseline else { return }
            // Closing without an answer still owes the user the offer.
            presentation.requestRestart()
        }
        .onChange(of: presentation.session == nil) { _, ended in
            if ended { dismissWindow(id: "stream-settings-window") }
        }
    }
}

private struct WindowStreamTopOrnamentHost: View {
    let model: StreamSessionModel
    let onExit: () -> Void
    let onOpenSettings: () -> Void
    let onOpen3DSettings: () -> Void
    let onSetKeyboardVisible: (Bool) -> Void
    let onEnterCinemaPlayer: () -> Void
    let onToggleImmersiveScreen: () -> Void

    @Bindable private var settings = StreamSettingsStore.shared

    var body: some View {
        if settings.controlBarPosition == .top {
            VStack(spacing: 8) {
                StreamTopOrnamentView(model: model)
                StreamBottomOrnamentView(
                    model: model,
                    onExit: onExit,
                    onOpenSettings: onOpenSettings,
                    onOpen3DSettings: onOpen3DSettings,
                    onSetKeyboardVisible: onSetKeyboardVisible,
                    onEnterCinemaPlayer: onEnterCinemaPlayer,
                    isImmersiveScreenActive: false,
                    onToggleImmersiveScreen: onToggleImmersiveScreen
                )
            }
            .padding(.bottom, 30)
            .offset(z: -14)
        } else {
            StreamTopOrnamentView(model: model)
        }
    }
}

private struct WindowStreamBottomOrnamentHost: View {
    let model: StreamSessionModel
    let onExit: () -> Void
    let onOpenSettings: () -> Void
    let onOpen3DSettings: () -> Void
    let onSetKeyboardVisible: (Bool) -> Void
    let onEnterCinemaPlayer: () -> Void
    let onToggleImmersiveScreen: () -> Void

    @Bindable private var settings = StreamSettingsStore.shared

    var body: some View {
        if settings.controlBarPosition == .bottom {
            StreamBottomOrnamentView(
                model: model,
                onExit: onExit,
                onOpenSettings: onOpenSettings,
                onOpen3DSettings: onOpen3DSettings,
                onSetKeyboardVisible: onSetKeyboardVisible,
                onEnterCinemaPlayer: onEnterCinemaPlayer,
                isImmersiveScreenActive: false,
                onToggleImmersiveScreen: onToggleImmersiveScreen
            )
        }
    }
}

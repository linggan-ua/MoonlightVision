//
//  StreamImmersiveView.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

import ARKit
import AVFoundation
import os
import QuartzCore
import RealityKit
import SwiftUI
import UIKit

/// Unbounded mixed-reality curved screen hosted in an `ImmersiveSpace`.
/// Removes the 2D window width cap (~2 m / ~2600 pt) so 32:9 ultrawide curved
/// streams can span 3–7 m while delivering native-feeling 90 Hz drag bar
/// (with release inertia & damped viewer-facing follow) and corner resize arcs.
struct StreamImmersiveView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    @Bindable private var settings = StreamSettingsStore.shared
    @State private var presentation = StreamPresentation.shared

    var body: some View {
        Group {
            if let model = presentation.session {
                StreamImmersiveContent(
                    model: model,
                    onExitImmersive: {
                        Task { @MainActor in
                            StreamKeyboardWindowState.shared.wantsKeyboard = false
                            presentation.isImmersiveModeActive = false
                            openWindow(id: "stream")
                            await dismissImmersiveSpace()
                        }
                    },
                    onDisconnect: {
                        Task { @MainActor in
                            StreamKeyboardWindowState.shared.wantsKeyboard = false
                            dismissWindow(id: "stream-keyboard")
                            dismissWindow(id: "stream-settings-window")
                            dismissWindow(id: "stream-3d-settings")
                            openWindow(id: "main")
                            presentation.close()
                            await dismissImmersiveSpace()
                        }
                    },
                    onSystemDismiss: {
                        // System dismissed the ImmersiveSpace externally (e.g. Digital Crown):
                        // seamlessly hand the live stream back to the 2D stream window instead
                        // of disconnecting.
                        StreamKeyboardWindowState.shared.wantsKeyboard = false
                        presentation.isImmersiveModeActive = false
                        openWindow(id: "stream")
                    },
                    onOpenSettings: {
                        openWindow(id: "stream-settings-window")
                    },
                    onOpen3DSettings: {
                        openWindow(id: "stream-3d-settings")
                    },
                    onDismissMainWindow: {
                        dismissWindow(id: "main")
                    }
                )
            } else {
                Color.clear
                    .task {
                        presentation.isImmersiveModeActive = false
                        await dismissImmersiveSpace()
                    }
            }
        }
        .preferredSurroundingsEffect(settings.dimSurroundings ? .dark : nil)
    }
}

private struct StreamImmersiveContent: View {
    let model: StreamSessionModel
    let onExitImmersive: () -> Void
    let onDisconnect: () -> Void
    let onSystemDismiss: () -> Void
    let onOpenSettings: () -> Void
    let onOpen3DSettings: () -> Void
    let onDismissMainWindow: () -> Void

    @Bindable private var settings = StreamSettingsStore.shared
    @State private var runtime = StreamImmersiveRuntime()
    @State private var activePanel: ImmersiveControlPanel?
    @State private var showKeyboard = false
    @State private var isKeyboardDragging = false

    private var screenAspect: Float {
        let aspect = StreamPictureGeometry.planeHeightToWidth(
            width: model.streamWidth,
            height: model.streamHeight,
            mode: model.videoMode,
            assumePacked: model.hasPackedFrame
        )
        return Float(aspect)
    }

    private var cornerRadiusFraction: Float {
        Float(settings.windowCornerRadius / 100.0)
    }

    private var curvatureFraction: Float {
        Float(settings.screenCurvature / 100.0)
    }

    private var isSBSPresentation: Bool {
        model.videoMode == .sideBySide3D
    }

    var body: some View {
        immersiveRealityView
            .gesture(screenSpatialGesture)
            .gesture(unifiedHandleDragGesture)
            .task {
                model.setBackgrounded(false)
                // Dismiss the main window if pushWindow restored it right after
                // dismissing the 2D stream window.
                onDismissMainWindow()
                try? await Task.sleep(for: .milliseconds(200))
                if !Task.isCancelled {
                    onDismissMainWindow()
                }
                await runtime.loadSBSMaterialIfNeeded(currentTexture: model.videoTexture)
                runtime.applyScreenMaterial(
                    isSBS: isSBSPresentation,
                    texture: model.videoTexture
                )
            }
            .task {
                await runtime.startHeadTracking()
            }
            .onDisappear {
                // If the ImmersiveSpace was dismissed externally (e.g. Digital Crown)
                // without going through onExitImmersive or onDisconnect, seamlessly
                // reopen the 2D stream window so the stream stays alive.
                if StreamPresentation.shared.isImmersiveModeActive {
                    onSystemDismiss()
                }
                runtime.stopImmersiveSpatialAudio()
                runtime.stopHeadTracking()
            }
            .onChange(of: settings.spatialAudio, initial: true) { _, enabled in
                runtime.setImmersiveSpatialAudio(
                    enabled: enabled && settings.spatialAudioFollowsScreen,
                    volume: Float(model.volume)
                )
            }
            .onChange(of: settings.spatialAudioFollowsScreen) { _, followsScreen in
                runtime.setImmersiveSpatialAudio(
                    enabled: settings.spatialAudio && followsScreen,
                    volume: Float(model.volume)
                )
            }
            .onChange(of: model.volume) { _, volume in
                runtime.setImmersiveSpatialAudioVolume(Float(volume))
            }
            .onChange(of: model.videoTexture.map(ObjectIdentifier.init)) { _, _ in
                runtime.applyScreenMaterial(
                    isSBS: isSBSPresentation,
                    texture: model.videoTexture
                )
            }
            .onChange(of: model.videoMode) { _, _ in
                runtime.applyScreenMaterial(
                    isSBS: isSBSPresentation,
                    texture: model.videoTexture
                )
                syncLayoutParameters(rebuildCollision: true)
            }
            .onChange(of: settings.screenCurvature) { _, _ in
                syncLayoutParameters(rebuildCollision: true)
            }
            .onChange(of: settings.windowCornerRadius) { _, _ in
                syncLayoutParameters(rebuildCollision: true)
            }
            .onChange(of: settings.controlBarPosition) { _, _ in
                syncLayoutParameters(rebuildCollision: false)
                runtime.updateOverlayPositions(
                    showSBSConfirm: model.showSBSConfirm,
                    hasActivePanel: activePanel != nil,
                    showKeyboard: showKeyboard
                )
            }
            .onChange(of: settings.sbsOnly) { _, _ in
                model.applyVideoModeAfterSBSOnlyChange()
                syncLayoutParameters(rebuildCollision: true)
            }
            .onChange(of: settings.packedSBSInput) { _, _ in
                model.refreshSBSLayout()
                syncLayoutParameters(rebuildCollision: true)
            }
            .onChange(of: settings.mouseInputMode) { _, _ in
                model.refreshChromeVisibility()
            }
            .onChange(of: model.isMouseCaptured) { _, captured in
                runtime.updateOverlayPositions(
                    showSBSConfirm: model.showSBSConfirm,
                    hasActivePanel: activePanel != nil,
                    showKeyboard: showKeyboard,
                    isMouseCaptured: captured
                )
            }
            .onChange(of: model.hidesStreamChrome) { _, _ in
                if model.hidesStreamChrome {
                    activePanel = nil
                }
                runtime.setHandlesEnabled(!model.hidesStreamChrome && !model.showSBSConfirm)
            }
            .onChange(of: model.showSBSConfirm) { _, _ in
                if model.showSBSConfirm {
                    activePanel = nil
                }
                runtime.setHandlesEnabled(!model.hidesStreamChrome && !model.showSBSConfirm)
                runtime.updateOverlayPositions(
                    showSBSConfirm: model.showSBSConfirm,
                    hasActivePanel: activePanel != nil
                )
            }
            .onChange(of: activePanel) { _, panel in
                runtime.updateOverlayPositions(
                    showSBSConfirm: model.showSBSConfirm,
                    hasActivePanel: panel != nil,
                    showKeyboard: showKeyboard
                )
            }
            .onChange(of: showKeyboard) { _, visible in
                runtime.updateOverlayPositions(
                    showSBSConfirm: model.showSBSConfirm,
                    hasActivePanel: activePanel != nil,
                    showKeyboard: visible
                )
            }
    }

    private var immersiveRealityView: some View {
        RealityView { content, attachments in
            runtime.configureScene(
                content: content,
                attachments: attachments,
                aspect: screenAspect,
                cornerRadiusFraction: cornerRadiusFraction,
                curvatureFraction: curvatureFraction,
                isSBS: isSBSPresentation,
                texture: model.videoTexture,
                showHandles: !model.hidesStreamChrome && !model.showSBSConfirm,
                showSBSConfirm: model.showSBSConfirm
            )
            _ = content.subscribe(to: SceneEvents.Update.self) { event in
                SceneTickMonitor.shared.tick()
                if let frame = model.frameMailbox.collect() {
                    MainActor.assumeIsolated {
                        runtime.bind(frame)
                    }
                }
                MainActor.assumeIsolated {
                    runtime.stepFrame(
                        deltaTime: Float(event.deltaTime),
                        showSBSConfirm: model.showSBSConfirm
                    )
                }
            }
        } update: { _, attachments in
            runtime.attachOverlays(attachments: attachments)
            runtime.setHandlesEnabled(!model.hidesStreamChrome && !model.showSBSConfirm)
            runtime.updateOverlayPositions(
                showSBSConfirm: model.showSBSConfirm,
                hasActivePanel: activePanel != nil,
                showKeyboard: showKeyboard,
                isMouseCaptured: model.isMouseCaptured
            )
        } attachments: {
            Attachment(id: "immersiveControlBar") {
                StreamBottomOrnamentView(
                    model: model,
                    onExit: onDisconnect,
                    onOpenSettings: onOpenSettings,
                    onOpen3DSettings: onOpen3DSettings,
                    onSetKeyboardVisible: { visible in
                        showKeyboard = visible
                    },
                    onEnterCinemaPlayer: nil,
                    isImmersiveScreenActive: true,
                    onToggleImmersiveScreen: onExitImmersive,
                    immersivePanel: $activePanel
                )
            }

            Attachment(id: "immersivePointerSurface") {
                // Microscopic non-interactive host while uncaptured (so it keeps
                // physical keyboard first-responder alive without ever blocking
                // gaze on the control bar or drag bar); expands to cover the
                // screen only while mouse capture is active so prefersPointerLocked
                // engages cleanly for free cursor movement.
                if StreamPresentation.shared.isImmersiveModeActive {
                    StreamWindowInputViewRepresentable(view: model.inputView, supportsPointerLock: true)
                        .frame(
                            width: model.isMouseCaptured ? 1280 : 1,
                            height: model.isMouseCaptured ? max(1280 * CGFloat(screenAspect), 320) : 1
                        )
                        .allowsHitTesting(model.isMouseCaptured)
                } else {
                    Color.clear.frame(width: 1, height: 1)
                }
            }

            Attachment(id: "immersivePanel") {
                ImmersiveControlPanelView(activePanel: $activePanel)
            }

            Attachment(id: "immersiveKeyboard") {
                if showKeyboard {
                    VirtualKeyboardView(
                        input: model.keyboardInput,
                        isActive: true,
                        showsGlassBackground: true
                    )
                    .fixedSize()
                } else {
                    Color.clear.frame(width: 1, height: 1)
                }
            }

            Attachment(id: "immersiveKeyboardClose") {
                if showKeyboard {
                    ImmersiveKeyboardChromeBar(isDragging: isKeyboardDragging) {
                        ImmersiveTactileAudio.shared.playDockDetach()
                        StreamKeyboardWindowState.shared.wantsKeyboard = false
                        showKeyboard = false
                    }
                } else {
                    Color.clear.frame(width: 1, height: 1)
                }
            }

            Attachment(id: "immersiveStats") {
                StreamTopOrnamentView(model: model)
            }

            Attachment(id: "immersiveSBSConfirm") {
                if model.showSBSConfirm {
                    SBSConfirmCard(
                        localConversion: !model.hasPackedFrame,
                        onEnable: {
                            model.showSBSConfirm = false
                            model.videoMode = .sideBySide3D
                        },
                        onSBSOnly: {
                            model.showSBSConfirm = false
                            model.sbsOnly = true
                            model.videoMode = .sideBySide3D
                        },
                        onShowSettings: onOpen3DSettings,
                        onCancel: {
                            model.showSBSConfirm = false
                        }
                    )
                } else {
                    Color.clear.frame(width: 1, height: 1)
                }
            }
        }
    }

    private var screenSpatialGesture: some Gesture {
        SpatialEventGesture()
            .targetedToEntity(runtime.screenEntity)
            .onChanged { value in
                handleScreenSpatialEvents(value)
            }
            .onEnded { value in
                handleScreenSpatialEvents(value)
            }
    }

    /// Single unified drag gesture (matching PrismXR's `theaterDragGesture`) so
    /// SwiftUI never arbitrates between competing DragGestures on the same RealityView.
    private var unifiedHandleDragGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .targetedToAnyEntity()
            .onChanged { value in
                runtime.handleEntityDragChanged(
                    value,
                    showSBSConfirm: model.showSBSConfirm
                )
                if isKeyboardDragging != runtime.isKeyboardDragBarActive {
                    isKeyboardDragging = runtime.isKeyboardDragBarActive
                }
            }
            .onEnded { _ in
                runtime.handleEntityDragEnded(showSBSConfirm: model.showSBSConfirm)
                if isKeyboardDragging {
                    isKeyboardDragging = false
                }
            }
    }

    private func syncLayoutParameters(rebuildCollision: Bool) {
        runtime.updateParameters(
            aspect: screenAspect,
            cornerRadiusFraction: cornerRadiusFraction,
            curvatureFraction: curvatureFraction,
            rebuildCollision: rebuildCollision,
            showSBSConfirm: model.showSBSConfirm
        )
    }

    private func handleScreenSpatialEvents(_ value: EntityTargetValue<SpatialEventCollection>) {
        guard !model.showSBSConfirm,
              !runtime.isHandleInteractionActive,
              let geometry = runtime.planeGeometry else { return }
        for event in value.gestureValue {
            if event.kind == .pointer {
                model.enterMouseCaptureFromCurvedPointer()
            } else {
                let meshPos = value.convert(event.location3D, from: .local, to: runtime.screenEntity)
                let uv = StreamVideoPlaneMesh.normalizedUV(fromMeshPosition: meshPos, geometry: geometry)
                model.handleSpatialTouch(id: event.id, phase: event.phase, normalizedUV: uv)
            }
        }
    }
}

/// Pure RealityKit runtime for the unbounded immersive screen.
/// All per-frame drag, resize, inertia, damped facing, and handle animations
/// mutate RealityKit entities directly (zero SwiftUI `@State` writes during
/// interaction), delivering silky 90 Hz responsiveness identical to PrismXR.
@MainActor
private final class StreamImmersiveRuntime {
    let rigEntity = Entity()
    let screenEntity = ModelEntity()
    let dragBarEntity = ModelEntity()
    let leftResizeEntity = ModelEntity()
    let rightResizeEntity = ModelEntity()

    // Independent rig for the virtual keyboard (docked below the screen by
    // default; can be dragged freely into 3D space, resized, or magnetically
    // snapped back beneath the screen).
    let keyboardRigEntity = Entity()
    let keyboardDragBarEntity = ModelEntity()
    let keyboardLeftResizeEntity = ModelEntity()
    let keyboardRightResizeEntity = ModelEntity()
    /// Translucent rounded-rect outline shown beneath the screen when dragging
    /// a detached keyboard near the magnetic dock slot.
    let keyboardDockGuideEntity = ModelEntity()

    var controlBarAttachment: ViewAttachmentEntity?
    var pointerSurfaceAttachment: ViewAttachmentEntity?
    var panelAttachment: ViewAttachmentEntity?
    var keyboardAttachment: ViewAttachmentEntity?
    var keyboardCloseAttachment: ViewAttachmentEntity?
    var statsAttachment: ViewAttachmentEntity?
    var sbsConfirmAttachment: ViewAttachmentEntity?
    var planeHost: StreamVideoPlaneMesh.Host?
    var planeGeometry: StreamVideoPlaneMesh.Geometry?
    private var screenColliderTask: Task<Void, Never>?

    private var sbsMaterial: ShaderGraphMaterial?
    private var lastDrawableQueue: TextureResource.DrawableQueue?
    private var currentTexture: TextureResource?
    private var currentIsSBS = false

    // Geometry parameters (updated without triggering SwiftUI body during drag/resize)
    private var screenAspect: Float = 9.0 / 16.0
    private var cornerRadiusFraction: Float = 0.012
    private var curvatureFraction: Float = 0
    private var liveWidth: Float
    private var livePosition: SIMD3<Float>

    // Drag & inertia state (exact PrismXR constants, generous bounds)
    private static let minWidth: Float = 0.5
    private static let maxWidth: Float = 14.0
    private static let minDistance: Float = 0.45
    private static let maxDistance: Float = 12.0
    private static let dragInertiaDecelerationPerSecond: Float = 6.5
    private static let dragInertiaStopSpeed: Float = 0.015
    private static let dragFacingFollowResponsePerSecond: Float = 16.0
    private static let resizeSensitivityGain: Float = 1.35
    private static let visualBlend: Float = 0.26

    private var dragStartPosition: SIMD3<Float>?
    private var dragStartGesturePoint: SIMD3<Float>?
    private var lastDragGesturePoint: SIMD3<Float>?
    private var lastDragSampleTime: CFTimeInterval = 0
    private var dragReleaseVelocity: SIMD3<Float> = .zero
    private var inertiaVelocity: SIMD3<Float> = .zero

    private var resizeStartWidth: Float?
    private var resizeStartGesturePoint: SIMD3<Float>?
    private var resizeStartCenter: SIMD3<Float>?

    private var isDragBarPinching = false
    private var isLeftResizePinching = false
    private var isRightResizePinching = false
    private var visualsNeedSettling = false

    // Keyboard dock / free-float / resize state
    private static let kbHalfWidth: Float = 0.29
    private static let kbHalfHeight: Float = 0.132
    private static let kbMinScale: Float = 0.55
    private static let kbMaxScale: Float = 2.4
    private static let kbFreeMinScale: Float = 0.35
    private static let kbFreeMaxScale: Float = 6.0
    private static let kbSnapDistance: Float = 0.26
    private static let kbGuideRevealDistance: Float = 0.58
    private static let kbDetachDistance: Float = 0.14
    private static let kbDockedTiltUpQuat = simd_quatf(angle: -12.0 * .pi / 180.0, axis: SIMD3<Float>(1, 0, 0))

    private var isKeyboardVisible = false
    private var isKeyboardDocked = true
    private var isKeyboardSnapping = false
    private var isKbInSnapZone = false
    private var kbDockGuideAlpha: Float = 0.0
    private var keyboardPosition: SIMD3<Float> = SIMD3<Float>(0, 1.0, -1.6)
    private var keyboardScale: Float = 1.0
    private var kbDragStartPosition: SIMD3<Float>?
    private var kbDragStartGesturePoint: SIMD3<Float>?
    private var kbLastDragGesturePoint: SIMD3<Float>?
    private var kbLastDragSampleTime: CFTimeInterval = 0
    private var kbDragReleaseVelocity: SIMD3<Float> = .zero
    private var kbInertiaVelocity: SIMD3<Float> = .zero
    private var kbFacingNeedsSettling = false
    private var kbResizeStartScale: Float?
    private var kbResizeStartGesturePoint: SIMD3<Float>?
    private var isKbDragBarPinching = false
    private var isKbLeftResizePinching = false
    private var isKbRightResizePinching = false
    private var kbDragBarWhite: Float = 1.0
    private var kbDragBarAlpha: Float = 0.0
    private var kbDragBarOpacity: Float = 1.0
    private var kbDragBarScaleFactor: Float = 1.0
    private var kbLeftResizeWhite: Float = 0.45
    private var kbLeftResizeAlpha: Float = 0.0
    private var kbLeftResizeScaleFactor: Float = 1.0
    private var kbRightResizeWhite: Float = 0.45
    private var kbRightResizeAlpha: Float = 0.0
    private var kbRightResizeScaleFactor: Float = 1.0

    // Animated visual channels (PrismXR-style smooth transitions)
    private var dragBarWhite: Float = 0.82
    private var dragBarAlpha: Float = 0.58
    private var dragBarOpacity: Float = 1.0
    private var dragBarScaleFactor: Float = 1.0

    private var leftResizeWhite: Float = 0.45
    private var leftResizeAlpha: Float = 0.0
    private var leftResizeScaleFactor: Float = 1.0

    private var rightResizeWhite: Float = 0.45
    private var rightResizeAlpha: Float = 0.0
    private var rightResizeScaleFactor: Float = 1.0

    private var screenOpacity: Float = 1.0
    private var keyboardOpacity: Float = 1.0

    private let arSession = ARKitSession()
    private let worldTracking = WorldTrackingProvider()
    private var trackingActive = false
    private var hasConfiguredScene = false

    // RealityKit screen-anchored spatial audio (moves 1:1 with rigEntity)
    private let leftSpeakerEntity = Entity()
    private let rightSpeakerEntity = Entity()
    private let centerSpeakerEntity = Entity()
    private var spatialAudioFeeder: ImmersiveSpatialAudioFeeder?
    private var leftAudioController: AudioGeneratorController?
    private var rightAudioController: AudioGeneratorController?
    private var centerAudioController: AudioGeneratorController?
    private var wantsImmersiveSpatialAudio = false
    private var isImmersiveSpatialAudioActive = false
    private var immersiveSpatialAudioVolume: Float = 1.0

    private var isScreenHandleInteractionActive: Bool {
        isDragBarPinching || isLeftResizePinching || isRightResizePinching
    }

    private var isKeyboardHandleInteractionActive: Bool {
        isKbDragBarPinching || isKbLeftResizePinching || isKbRightResizePinching
    }

    var isKeyboardDragBarActive: Bool {
        isKbDragBarPinching
    }

    var isHandleInteractionActive: Bool {
        isScreenHandleInteractionActive || isKeyboardHandleInteractionActive
    }

    init() {
        let settings = StreamSettingsStore.shared
        liveWidth = Float(min(max(settings.immersiveScreenWidth, Double(Self.minWidth)), Double(Self.maxWidth)))
        livePosition = SIMD3<Float>(
            Float(settings.immersiveScreenPosX),
            Float(settings.immersiveScreenPosY),
            Float(settings.immersiveScreenPosZ)
        )
    }

    // MARK: - Scene setup

    func configureScene(
        content: RealityViewContent,
        attachments: RealityViewAttachments,
        aspect: Float,
        cornerRadiusFraction: Float,
        curvatureFraction: Float,
        isSBS: Bool,
        texture: TextureResource?,
        showHandles: Bool,
        showSBSConfirm: Bool
    ) {
        self.screenAspect = aspect
        self.cornerRadiusFraction = cornerRadiusFraction
        self.curvatureFraction = curvatureFraction
        self.currentIsSBS = isSBS
        self.currentTexture = texture

        if !hasConfiguredScene {
            hasConfiguredScene = true
            rigEntity.position = livePosition
            rigEntity.orientation = viewerFacingOrientation(for: livePosition)
            content.add(rigEntity)

            screenEntity.name = "ImmersiveStreamScreen"
            screenEntity.components.set(OpacityComponent(opacity: 1.0))
            screenEntity.components.set(InputTargetComponent())
            rigEntity.addChild(screenEntity)

            configureSpatialAudioSpeakers()
            configureControlHandles()

            keyboardRigEntity.name = "ImmersiveKeyboardRig"
            keyboardRigEntity.isEnabled = false
            content.add(keyboardRigEntity)
            configureKeyboardControlHandles()

            keyboardDockGuideEntity.name = "ImmersiveKeyboardDockGuide"
            keyboardDockGuideEntity.components.set(ModelComponent(
                mesh: Self.makeRoundedRectOutlineMesh(
                    width: Self.kbHalfWidth * 2.0,
                    height: Self.kbHalfHeight * 2.0,
                    cornerRadius: 0.036,
                    thickness: 0.008
                ),
                materials: [Self.makeDockGuideMaterial(isReadyToSnap: false, alpha: 0.0)]
            ))
            keyboardDockGuideEntity.components.set(GroundingShadowComponent(castsShadow: false))
            keyboardDockGuideEntity.isEnabled = false
            content.add(keyboardDockGuideEntity)
        }

        attachOverlays(attachments: attachments)
        setHandlesEnabled(showHandles)
        rebuildGeometryAndLayout(rebuildCollision: true, showSBSConfirm: showSBSConfirm)
        applyScreenMaterial(isSBS: isSBS, texture: texture)
        syncImmersiveSpatialAudio()
    }

    // MARK: - Screen-Anchored Spatial Audio

    private func configureSpatialAudioSpeakers() {
        let spatial = SpatialAudioComponent(
            gain: .zero,
            directLevel: .zero,
            reverbLevel: .zero,
            directivity: .beam(focus: 0),
            distanceAttenuation: .rolloff(factor: 0.0)
        )
        leftSpeakerEntity.name = "ImmersiveLeftSpeaker"
        leftSpeakerEntity.components.set(spatial)
        rigEntity.addChild(leftSpeakerEntity)

        rightSpeakerEntity.name = "ImmersiveRightSpeaker"
        rightSpeakerEntity.components.set(spatial)
        rigEntity.addChild(rightSpeakerEntity)

        centerSpeakerEntity.name = "ImmersiveCenterSpeaker"
        centerSpeakerEntity.components.set(spatial)
        rigEntity.addChild(centerSpeakerEntity)
    }

    private func updateSpatialAudioSpeakerPositions(for geometry: StreamVideoPlaneMesh.Geometry) {
        let halfWidth = geometry.physicalWidth * 0.5
        let metrics = StreamVideoPlaneMesh.metrics(for: geometry)
        let speakerSpan = min(halfWidth * 0.60, 2.2)

        let sx: Float
        let sz: Float
        let centerZ: Float
        if metrics.radius.isFinite, metrics.radius > 0.01 {
            let theta = min(speakerSpan / metrics.radius, metrics.arcAngle * 0.45)
            sx = metrics.radius * sin(theta)
            sz = (metrics.radius - metrics.radius * cos(theta)) - metrics.sagitta * 0.5
            centerZ = -metrics.sagitta * 0.5
        } else {
            sx = speakerSpan
            sz = 0
            centerZ = 0
        }

        leftSpeakerEntity.position = SIMD3<Float>(-sx, 0, sz)
        rightSpeakerEntity.position = SIMD3<Float>(sx, 0, sz)
        centerSpeakerEntity.position = SIMD3<Float>(0, 0, centerZ)
    }

    func setImmersiveSpatialAudio(enabled: Bool, volume: Float) {
        wantsImmersiveSpatialAudio = enabled
        immersiveSpatialAudioVolume = max(0, min(1, volume))
        spatialAudioFeeder?.setVolume(immersiveSpatialAudioVolume)
        guard hasConfiguredScene else { return }
        syncImmersiveSpatialAudio()
    }

    func setImmersiveSpatialAudioVolume(_ volume: Float) {
        immersiveSpatialAudioVolume = max(0, min(1, volume))
        spatialAudioFeeder?.setVolume(immersiveSpatialAudioVolume)
    }

    func stopImmersiveSpatialAudio() {
        wantsImmersiveSpatialAudio = false
        teardownImmersiveSpatialAudio()
    }

    private func syncImmersiveSpatialAudio() {
        if wantsImmersiveSpatialAudio {
            activateImmersiveSpatialAudioIfNeeded()
        } else {
            teardownImmersiveSpatialAudio()
        }
    }

    private func activateImmersiveSpatialAudioIfNeeded() {
        guard !isImmersiveSpatialAudioActive else { return }

        let feeder = ImmersiveSpatialAudioFeeder()
        feeder.setVolume(immersiveSpatialAudioVolume)
        feeder.configure(sampleRate: 48_000)

        let config = AudioGeneratorConfiguration(layoutTag: kAudioChannelLayoutTag_Mono)
        do {
            let leftRing = feeder.leftRing
            let leftCtrl = try leftSpeakerEntity.prepareAudio(configuration: config) { isSilence, _, frameCount, audioBufferList in
                leftRing.read(
                    into: UnsafeMutableAudioBufferListPointer(audioBufferList),
                    frames: Int(frameCount),
                    isSilence: isSilence
                )
                return noErr
            }
            let rightRing = feeder.rightRing
            let rightCtrl = try rightSpeakerEntity.prepareAudio(configuration: config) { isSilence, _, frameCount, audioBufferList in
                rightRing.read(
                    into: UnsafeMutableAudioBufferListPointer(audioBufferList),
                    frames: Int(frameCount),
                    isSilence: isSilence
                )
                return noErr
            }
            let centerRing = feeder.centerRing
            let centerCtrl = try centerSpeakerEntity.prepareAudio(configuration: config) { isSilence, _, frameCount, audioBufferList in
                centerRing.read(
                    into: UnsafeMutableAudioBufferListPointer(audioBufferList),
                    frames: Int(frameCount),
                    isSilence: isSilence
                )
                return noErr
            }

            leftCtrl.play()
            rightCtrl.play()
            centerCtrl.play()

            spatialAudioFeeder = feeder
            leftAudioController = leftCtrl
            rightAudioController = rightCtrl
            centerAudioController = centerCtrl
            isImmersiveSpatialAudioActive = true

            StreamAudioRenderer.setExternalPCMHandler { samples, frames, sampleRate, channelCount in
                feeder.ingest(
                    samples: samples,
                    frames: frames,
                    sampleRate: sampleRate,
                    channelCount: channelCount
                )
            }
        } catch {
            NSLog("[ImmersiveAudio] Failed to start RealityKit spatial audio: %@", "\(error)")
            teardownImmersiveSpatialAudio()
        }
    }

    private func teardownImmersiveSpatialAudio() {
        guard isImmersiveSpatialAudioActive || spatialAudioFeeder != nil else { return }
        StreamAudioRenderer.setExternalPCMHandler(nil)
        spatialAudioFeeder?.setSuspended(true)
        leftAudioController?.stop()
        rightAudioController?.stop()
        centerAudioController?.stop()
        leftAudioController = nil
        rightAudioController = nil
        centerAudioController = nil
        spatialAudioFeeder = nil
        isImmersiveSpatialAudioActive = false
    }

    func attachOverlays(attachments: RealityViewAttachments) {
        if let bar = attachments.entity(for: "immersiveControlBar"), bar.parent == nil {
            bar.name = "ImmersiveControlBarAttachment"
            rigEntity.addChild(bar)
            controlBarAttachment = bar
        }
        if let pointerSurface = attachments.entity(for: "immersivePointerSurface"), pointerSurface.parent == nil {
            pointerSurface.name = "ImmersivePointerSurfaceAttachment"
            rigEntity.addChild(pointerSurface)
            pointerSurfaceAttachment = pointerSurface
        }
        if let panel = attachments.entity(for: "immersivePanel"), panel.parent == nil {
            panel.name = "ImmersiveControlPanelAttachment"
            rigEntity.addChild(panel)
            panelAttachment = panel
        }
        if let keyboard = attachments.entity(for: "immersiveKeyboard"), keyboard.parent == nil {
            keyboard.name = "ImmersiveKeyboardAttachment"
            keyboard.components.set(OpacityComponent(opacity: keyboardOpacity))
            keyboardRigEntity.addChild(keyboard)
            keyboardAttachment = keyboard
        }
        if let kbClose = attachments.entity(for: "immersiveKeyboardClose"), kbClose.parent == nil {
            kbClose.name = "ImmersiveKeyboardCloseAttachment"
            kbClose.components.set(OpacityComponent(opacity: kbDragBarOpacity))
            keyboardRigEntity.addChild(kbClose)
            keyboardCloseAttachment = kbClose
            updateKeyboardHandleLocalLayout()
        }
        if let stats = attachments.entity(for: "immersiveStats"), stats.parent == nil {
            stats.name = "ImmersiveStatsAttachment"
            rigEntity.addChild(stats)
            statsAttachment = stats
        }
        if let confirm = attachments.entity(for: "immersiveSBSConfirm"), confirm.parent == nil {
            confirm.name = "ImmersiveSBSConfirmAttachment"
            rigEntity.addChild(confirm)
            sbsConfirmAttachment = confirm
        }
    }

    func updateParameters(
        aspect: Float,
        cornerRadiusFraction: Float,
        curvatureFraction: Float,
        rebuildCollision: Bool,
        showSBSConfirm: Bool
    ) {
        self.screenAspect = aspect
        self.cornerRadiusFraction = cornerRadiusFraction
        self.curvatureFraction = curvatureFraction
        rebuildGeometryAndLayout(rebuildCollision: rebuildCollision, showSBSConfirm: showSBSConfirm)
    }

    func setHandlesEnabled(_ enabled: Bool) {
        dragBarEntity.isEnabled = enabled
        leftResizeEntity.isEnabled = enabled
        rightResizeEntity.isEnabled = enabled
        if !enabled {
            isDragBarPinching = false
            isLeftResizePinching = false
            isRightResizePinching = false
            stopInertiaMotion()
        }
        visualsNeedSettling = true
    }

    private func configureControlHandles() {
        dragBarEntity.name = "ImmersiveDragBar"
        dragBarEntity.components.set(ModelComponent(
            mesh: Self.makeRoundedDragBarMesh(width: 0.26, height: 0.018),
            materials: [Self.makeHandleMaterial(white: dragBarWhite, alpha: dragBarAlpha)]
        ))
        dragBarEntity.components.set(OpacityComponent(opacity: 1.0))
        dragBarEntity.components.set(InputTargetComponent())
        dragBarEntity.components.set(CollisionComponent(
            shapes: [.generateBox(width: 0.265, height: 0.020, depth: 0.025)],
            isStatic: true
        ))
        dragBarEntity.components.set(HoverEffectComponent(.highlight(
            HoverEffectComponent.HighlightHoverEffectStyle(
                color: .white,
                strength: 4.0,
                opacityFunction: .full
            )
        )))
        dragBarEntity.components.set(GroundingShadowComponent(castsShadow: false))
        rigEntity.addChild(dragBarEntity)

        configureResizeHandle(leftResizeEntity, isLeft: true)
        configureResizeHandle(rightResizeEntity, isLeft: false)
    }

    private func configureKeyboardControlHandles() {
        keyboardDragBarEntity.name = "ImmersiveKeyboardDragBar"
        keyboardDragBarEntity.components.set(ModelComponent(
            mesh: Self.makeRoundedDragBarMesh(width: 0.18, height: 0.014),
            materials: [Self.makeHandleMaterial(white: kbDragBarWhite, alpha: kbDragBarAlpha)]
        ))
        keyboardDragBarEntity.components.set(OpacityComponent(opacity: 1.0))
        keyboardDragBarEntity.components.set(InputTargetComponent())
        keyboardDragBarEntity.components.set(CollisionComponent(
            shapes: [.generateBox(width: 0.185, height: 0.018, depth: 0.025)],
            isStatic: true
        ))
        keyboardDragBarEntity.components.set(HoverEffectComponent(.highlight(
            HoverEffectComponent.HighlightHoverEffectStyle(
                color: .white,
                strength: 4.0,
                opacityFunction: .full
            )
        )))
        keyboardDragBarEntity.components.set(GroundingShadowComponent(castsShadow: false))
        keyboardRigEntity.addChild(keyboardDragBarEntity)

        configureKeyboardResizeHandle(keyboardLeftResizeEntity, isLeft: true)
        configureKeyboardResizeHandle(keyboardRightResizeEntity, isLeft: false)
        updateKeyboardHandleLocalLayout()
    }

    private func configureKeyboardResizeHandle(_ entity: ModelEntity, isLeft: Bool) {
        entity.name = isLeft ? "ImmersiveKeyboardLeftResize" : "ImmersiveKeyboardRightResize"
        entity.components.set(ModelComponent(
            mesh: Self.makeCornerArcMesh(innerRadius: 0.026, thickness: 0.011, flipX: isLeft),
            materials: [Self.makeHandleMaterial(white: 0.45, alpha: 0.0)]
        ))
        entity.components.set(OpacityComponent(opacity: 1.0))
        entity.components.set(InputTargetComponent())
        let kbSx: Float = isLeft ? -1 : 1
        entity.components.set(CollisionComponent(
            shapes: [
                ShapeResource.generateBox(width: 0.044, height: 0.044, depth: 0.025)
                    .offsetBy(translation: SIMD3<Float>(kbSx * 0.019, -0.019, 0))
            ],
            isStatic: true
        ))
        entity.components.set(HoverEffectComponent(.highlight(
            HoverEffectComponent.HighlightHoverEffectStyle(
                color: .white,
                strength: 6.0,
                opacityFunction: .full
            )
        )))
        entity.components.set(GroundingShadowComponent(castsShadow: false))
        keyboardRigEntity.addChild(entity)
    }

    private func updateKeyboardHandleLocalLayout() {
        let frontZ: Float = 0.012
        keyboardDragBarEntity.scale = SIMD3<Float>(repeating: kbDragBarScaleFactor)
        keyboardDragBarEntity.position = SIMD3<Float>(0, -Self.kbHalfHeight - 0.032, frontZ)

        // Offset by -20 pt / 1360 pt/m so the 245 pt drag bar capsule inside
        // ImmersiveKeyboardChromeBar aligns pixel-perfectly over keyboardDragBarEntity
        // while the close dot sits cleanly to its left.
        if let kbClose = keyboardCloseAttachment {
            kbClose.position = SIMD3<Float>(-0.0147, -Self.kbHalfHeight - 0.032, frontZ + 0.001)
        }

        keyboardLeftResizeEntity.scale = SIMD3<Float>(repeating: kbLeftResizeScaleFactor)
        keyboardLeftResizeEntity.position = SIMD3<Float>(-Self.kbHalfWidth + 0.006, -Self.kbHalfHeight + 0.006, frontZ)

        keyboardRightResizeEntity.scale = SIMD3<Float>(repeating: kbRightResizeScaleFactor)
        keyboardRightResizeEntity.position = SIMD3<Float>(Self.kbHalfWidth - 0.006, -Self.kbHalfHeight + 0.006, frontZ)
    }

    private func configureResizeHandle(_ entity: ModelEntity, isLeft: Bool) {
        entity.name = isLeft ? "ImmersiveLeftResizeHandle" : "ImmersiveRightResizeHandle"
        entity.components.set(ModelComponent(
            mesh: Self.makeCornerArcMesh(innerRadius: 0.036, thickness: 0.014, flipX: isLeft),
            materials: [Self.makeHandleMaterial(white: 0.45, alpha: 0.0)]
        ))
        entity.components.set(OpacityComponent(opacity: 1.0))
        entity.components.set(InputTargetComponent())
        let sx: Float = isLeft ? -1 : 1
        entity.components.set(CollisionComponent(
            shapes: [
                ShapeResource.generateBox(width: 0.058, height: 0.058, depth: 0.025)
                    .offsetBy(translation: SIMD3<Float>(sx * 0.026, -0.026, 0))
            ],
            isStatic: true
        ))
        entity.components.set(HoverEffectComponent(.highlight(
            HoverEffectComponent.HighlightHoverEffectStyle(
                color: .white,
                strength: 6.0,
                opacityFunction: .full
            )
        )))
        entity.components.set(GroundingShadowComponent(castsShadow: false))
        rigEntity.addChild(entity)
    }

    // MARK: - Per-frame 90 Hz update (Inertia, Damped Facing, Smooth Handle Visuals)

    func stepFrame(deltaTime: Float, showSBSConfirm: Bool) {
        let clampedDT = min(max(deltaTime, 1.0 / 240.0), 1.0 / 45.0)
        applyInertiaStep(deltaTime: clampedDT, showSBSConfirm: showSBSConfirm)
        applyDragFacingFollowStep(deltaTime: clampedDT)
        applyKeyboardStep(deltaTime: clampedDT)
        if visualsNeedSettling || isHandleInteractionActive {
            updateControlHandleVisuals()
        }
    }

    private func applyKeyboardStep(deltaTime: Float) {
        guard isKeyboardVisible else { return }
        if isKeyboardSnapping, let geom = planeGeometry {
            let (dockPos, dockRot, dockScale) = dockedKeyboardWorldTransform(for: geom)
            let step = Float(1.0 - exp(-Double(16.0 * deltaTime)))
            keyboardPosition = keyboardPosition + (dockPos - keyboardPosition) * step
            keyboardRigEntity.position = keyboardPosition
            keyboardRigEntity.orientation = simd_slerp(keyboardRigEntity.orientation, dockRot, step)
            let curScale = keyboardRigEntity.scale.x
            let nextScale = curScale + (dockScale - curScale) * step
            keyboardRigEntity.scale = SIMD3<Float>(repeating: nextScale)
            if simd_length(dockPos - keyboardPosition) < 0.002 && abs(dockScale - nextScale) < 0.002 {
                isKeyboardSnapping = false
                keyboardPosition = dockPos
                keyboardRigEntity.position = dockPos
                keyboardRigEntity.orientation = dockRot
                keyboardRigEntity.scale = SIMD3<Float>(repeating: dockScale)
            }
        } else if !isKeyboardDocked {
            // 1. Release inertia glide (identical physics to the main screen).
            if !isKbDragBarPinching {
                let speed = simd_length(kbInertiaVelocity)
                if speed > Self.dragInertiaStopSpeed {
                    let damping = Float(exp(Double(-Self.dragInertiaDecelerationPerSecond * deltaTime)))
                    kbInertiaVelocity *= damping
                    if simd_length(kbInertiaVelocity) <= Self.dragInertiaStopSpeed {
                        kbInertiaVelocity = .zero
                        kbDragReleaseVelocity = .zero
                    } else {
                        let proposed = clampPosition(keyboardPosition + kbInertiaVelocity * deltaTime)
                        keyboardPosition = proposed
                        keyboardRigEntity.position = proposed
                    }
                }
            } else {
                kbInertiaVelocity = .zero
            }

            // 2. Damped viewer-facing follow (with -12° upward typing tilt)
            // during drag, inertia glide, and final orientation settle.
            let kbInertiaActive = simd_length(kbInertiaVelocity) > Self.dragInertiaStopSpeed
            if isKbDragBarPinching || kbInertiaActive || kbFacingNeedsSettling {
                let targetRot = viewerFacingOrientation(for: keyboardPosition)
                let step = Float(1.0 - exp(-Double(Self.dragFacingFollowResponsePerSecond * deltaTime)))
                let nextRot = simd_slerp(
                    keyboardRigEntity.orientation,
                    targetRot,
                    min(max(step, 0.0), 1.0)
                )
                keyboardRigEntity.orientation = nextRot
                if !isKbDragBarPinching, !kbInertiaActive {
                    let dot = abs(simd_dot(nextRot.vector, targetRot.vector))
                    if dot > 0.9998 {
                        keyboardRigEntity.orientation = targetRot
                        kbFacingNeedsSettling = false
                    }
                }
            }
        }
    }

    private func applyInertiaStep(deltaTime: Float, showSBSConfirm: Bool) {
        guard !isDragBarPinching else {
            inertiaVelocity = .zero
            return
        }
        let speed = simd_length(inertiaVelocity)
        guard speed > Self.dragInertiaStopSpeed else {
            if inertiaVelocity != .zero {
                inertiaVelocity = .zero
                dragReleaseVelocity = .zero
                persistPosition()
            }
            return
        }

        let damping = Float(exp(Double(-Self.dragInertiaDecelerationPerSecond * deltaTime)))
        inertiaVelocity *= damping

        if simd_length(inertiaVelocity) <= Self.dragInertiaStopSpeed {
            inertiaVelocity = .zero
            dragReleaseVelocity = .zero
            persistPosition()
            return
        }

        let proposed = clampPosition(livePosition + inertiaVelocity * deltaTime)
        livePosition = proposed
        rigEntity.position = proposed
        if let geom = planeGeometry {
            updateControlHandleLayout(for: geom)
            updateOverlayPositions(for: geom, showSBSConfirm: showSBSConfirm)
        }
    }

    private func applyDragFacingFollowStep(deltaTime: Float) {
        let inertiaActive = simd_length(inertiaVelocity) > Self.dragInertiaStopSpeed
        guard isDragBarPinching || inertiaActive else { return }

        let targetRotation = viewerFacingOrientation(for: livePosition)
        let step = Float(1.0 - exp(-Double(Self.dragFacingFollowResponsePerSecond * deltaTime)))
        rigEntity.orientation = simd_slerp(
            rigEntity.orientation,
            targetRotation,
            min(max(step, 0.0), 1.0)
        )
        if isKeyboardVisible, isKeyboardDocked, !isKeyboardSnapping, let geom = planeGeometry {
            syncDockedKeyboardTransform(for: geom)
        }
    }

    private func updateControlHandleVisuals() {
        let resizeActive = isLeftResizePinching || isRightResizePinching
        let blend = Self.visualBlend

        // 1. Drag bar: hides while resizing, brightens and presses inward (0.88×) while pinched.
        let targetDragOpacity: Float = resizeActive ? 0.0 : 1.0
        dragBarOpacity = lerp(dragBarOpacity, targetDragOpacity, blend)
        dragBarEntity.components.set(OpacityComponent(opacity: dragBarOpacity))

        let targetDragWhite: Float = isDragBarPinching ? 1.0 : 0.82
        let targetDragAlpha: Float = isDragBarPinching ? 0.86 : 0.58
        let prevDragW = dragBarWhite
        let prevDragA = dragBarAlpha
        dragBarWhite = lerp(dragBarWhite, targetDragWhite, blend)
        dragBarAlpha = lerp(dragBarAlpha, targetDragAlpha, blend)
        if abs(dragBarWhite - prevDragW) > 0.002 || abs(dragBarAlpha - prevDragA) > 0.002 {
            if var comp = dragBarEntity.model {
                comp.materials = [Self.makeHandleMaterial(white: dragBarWhite, alpha: dragBarAlpha)]
                dragBarEntity.model = comp
            }
        }
        let targetDragScale: Float = isDragBarPinching ? 0.88 : 1.0
        dragBarScaleFactor = lerp(dragBarScaleFactor, targetDragScale, blend)

        // 2. Left & right resize arcs: invisible at rest (revealed by HoverEffect), solid & 0.88× while pinched.
        let leftSettled = updateResizeVisual(
            entity: leftResizeEntity,
            isActive: isLeftResizePinching,
            white: &leftResizeWhite,
            alpha: &leftResizeAlpha,
            scaleFactor: &leftResizeScaleFactor
        )
        let rightSettled = updateResizeVisual(
            entity: rightResizeEntity,
            isActive: isRightResizePinching,
            white: &rightResizeWhite,
            alpha: &rightResizeAlpha,
            scaleFactor: &rightResizeScaleFactor
        )

        // 3. Native window opacity dip while dragging or resizing so the real
        // room subtly anchors peripheral vision — scoped strictly to the window
        // being manipulated (screen vs. virtual keyboard).
        let targetScreenOpacity: Float = isScreenHandleInteractionActive ? 0.80 : 1.0
        screenOpacity = lerp(screenOpacity, targetScreenOpacity, blend)
        screenEntity.components.set(OpacityComponent(opacity: screenOpacity))

        let targetKeyboardOpacity: Float = isKeyboardHandleInteractionActive ? 0.80 : 1.0
        keyboardOpacity = lerp(keyboardOpacity, targetKeyboardOpacity, blend)
        keyboardAttachment?.components.set(OpacityComponent(opacity: keyboardOpacity))

        if let geom = planeGeometry {
            updateControlHandleLayout(for: geom)
        }

        // 4. Keyboard drag bar, native close dot & corner resize arcs.
        let kbResizeActive = isKbLeftResizePinching || isKbRightResizePinching
        let targetKbDragOpacity: Float = kbResizeActive ? 0.0 : 1.0
        kbDragBarOpacity = lerp(kbDragBarOpacity, targetKbDragOpacity, blend)
        keyboardDragBarEntity.components.set(OpacityComponent(opacity: kbDragBarOpacity))
        keyboardCloseAttachment?.components.set(OpacityComponent(opacity: kbDragBarOpacity))

        let targetKbDragWhite: Float = 1.0
        let targetKbDragAlpha: Float = isKbDragBarPinching ? 0.86 : 0.0
        let prevKbW = kbDragBarWhite
        let prevKbA = kbDragBarAlpha
        kbDragBarWhite = lerp(kbDragBarWhite, targetKbDragWhite, blend)
        kbDragBarAlpha = lerp(kbDragBarAlpha, targetKbDragAlpha, blend)
        if abs(kbDragBarWhite - prevKbW) > 0.002 || abs(kbDragBarAlpha - prevKbA) > 0.002 {
            if var comp = keyboardDragBarEntity.model {
                comp.materials = [Self.makeHandleMaterial(white: kbDragBarWhite, alpha: kbDragBarAlpha)]
                keyboardDragBarEntity.model = comp
            }
        }
        let targetKbDragScale: Float = isKbDragBarPinching ? 0.88 : 1.0
        kbDragBarScaleFactor = lerp(kbDragBarScaleFactor, targetKbDragScale, blend)

        let kbLeftSettled = updateResizeVisual(
            entity: keyboardLeftResizeEntity,
            isActive: isKbLeftResizePinching,
            white: &kbLeftResizeWhite,
            alpha: &kbLeftResizeAlpha,
            scaleFactor: &kbLeftResizeScaleFactor
        )
        let kbRightSettled = updateResizeVisual(
            entity: keyboardRightResizeEntity,
            isActive: isKbRightResizePinching,
            white: &kbRightResizeWhite,
            alpha: &kbRightResizeAlpha,
            scaleFactor: &kbRightResizeScaleFactor
        )
        updateKeyboardHandleLocalLayout()

        // 5. Magnetic keyboard dock guide outline: fades in softly as you bring
        // a detached keyboard near the screen bottom, and lights up bright cyan
        // when inside the snap-on-release zone.
        var targetGuideAlpha: Float = 0.0
        var guideReadyToSnap = false
        if isKeyboardVisible, isKbDragBarPinching, !isKeyboardDocked, let geom = planeGeometry {
            let (dockPos, dockRot, dockScale) = dockedKeyboardWorldTransform(for: geom)
            let dist = simd_length(keyboardPosition - dockPos)
            if dist < Self.kbGuideRevealDistance {
                guideReadyToSnap = dist <= Self.kbSnapDistance
                if guideReadyToSnap {
                    targetGuideAlpha = 0.88
                } else {
                    let proximity = 1.0 - (dist - Self.kbSnapDistance) / (Self.kbGuideRevealDistance - Self.kbSnapDistance)
                    targetGuideAlpha = 0.16 + 0.34 * min(max(proximity, 0), 1)
                }
                keyboardDockGuideEntity.position = dockPos
                keyboardDockGuideEntity.orientation = dockRot
                let pulseScale = guideReadyToSnap ? dockScale * 1.02 : dockScale
                keyboardDockGuideEntity.scale = SIMD3<Float>(repeating: pulseScale)
            }
        }
        let prevGuideAlpha = kbDockGuideAlpha
        kbDockGuideAlpha = lerp(kbDockGuideAlpha, targetGuideAlpha, blend)
        if kbDockGuideAlpha > 0.005 {
            keyboardDockGuideEntity.isEnabled = true
            if abs(kbDockGuideAlpha - prevGuideAlpha) > 0.002 || guideReadyToSnap != isKbInSnapZone {
                if var comp = keyboardDockGuideEntity.model {
                    comp.materials = [Self.makeDockGuideMaterial(isReadyToSnap: guideReadyToSnap, alpha: kbDockGuideAlpha)]
                    keyboardDockGuideEntity.model = comp
                }
            }
        } else {
            keyboardDockGuideEntity.isEnabled = false
        }
        let guideSettled = abs(kbDockGuideAlpha - targetGuideAlpha) < 0.004

        let dragSettled = abs(dragBarOpacity - targetDragOpacity) < 0.004
            && abs(dragBarWhite - targetDragWhite) < 0.004
            && abs(dragBarAlpha - targetDragAlpha) < 0.004
            && abs(dragBarScaleFactor - targetDragScale) < 0.004
            && abs(screenOpacity - targetScreenOpacity) < 0.004
            && abs(keyboardOpacity - targetKeyboardOpacity) < 0.004
            && abs(kbDragBarOpacity - targetKbDragOpacity) < 0.004
            && abs(kbDragBarWhite - targetKbDragWhite) < 0.004
            && abs(kbDragBarAlpha - targetKbDragAlpha) < 0.004
            && abs(kbDragBarScaleFactor - targetKbDragScale) < 0.004

        visualsNeedSettling = !(dragSettled && leftSettled && rightSettled && kbLeftSettled && kbRightSettled && guideSettled)
    }

    private func updateResizeVisual(
        entity: ModelEntity,
        isActive: Bool,
        white: inout Float,
        alpha: inout Float,
        scaleFactor: inout Float
    ) -> Bool {
        let blend = Self.visualBlend
        let targetWhite: Float = isActive ? 0.96 : 0.45
        let targetAlpha: Float = isActive ? 1.0 : 0.0
        let targetScale: Float = isActive ? 0.88 : 1.0

        let prevW = white
        let prevA = alpha
        white = lerp(white, targetWhite, blend)
        alpha = lerp(alpha, targetAlpha, blend)
        scaleFactor = lerp(scaleFactor, targetScale, blend)

        if abs(white - prevW) > 0.002 || abs(alpha - prevA) > 0.002 {
            if var comp = entity.model {
                comp.materials = [Self.makeHandleMaterial(white: white, alpha: alpha)]
                entity.model = comp
            }
        }
        return abs(white - targetWhite) < 0.004
            && abs(alpha - targetAlpha) < 0.004
            && abs(scaleFactor - targetScale) < 0.004
    }

    private func lerp(_ a: Float, _ b: Float, _ t: Float) -> Float {
        let next = a + (b - a) * t
        return abs(next - b) < 0.002 ? b : next
    }

    // MARK: - Unified Drag / Resize Gesture Handling (Zero SwiftUI @State churn)

    func handleEntityDragChanged(
        _ value: EntityTargetValue<DragGesture.Value>,
        showSBSConfirm: Bool
    ) {
        guard value.entity !== screenEntity else { return }
        if value.entity === dragBarEntity {
            handleDragBarChanged(value, showSBSConfirm: showSBSConfirm)
            return
        }
        if value.entity === leftResizeEntity || value.entity === rightResizeEntity {
            handleResizeChanged(
                value,
                isLeft: value.entity === leftResizeEntity,
                showSBSConfirm: showSBSConfirm
            )
            return
        }
        if value.entity === keyboardDragBarEntity {
            handleKeyboardDragChanged(value)
            return
        }
        if value.entity === keyboardLeftResizeEntity || value.entity === keyboardRightResizeEntity {
            handleKeyboardResizeChanged(value, isLeft: value.entity === keyboardLeftResizeEntity)
        }
    }

    func handleEntityDragEnded(showSBSConfirm: Bool) {
        let didDrag = isDragBarPinching
        let didResize = isLeftResizePinching || isRightResizePinching
        let didKbDrag = isKbDragBarPinching

        if didDrag {
            let speed = simd_length(dragReleaseVelocity)
            if speed > Self.dragInertiaStopSpeed {
                inertiaVelocity = dragReleaseVelocity
            } else {
                inertiaVelocity = .zero
                persistPosition()
            }
        }
        if didResize {
            persistWidth()
        }
        if didKbDrag, let geom = planeGeometry {
            let (dockPos, _, _) = dockedKeyboardWorldTransform(for: geom)
            if simd_length(keyboardPosition - dockPos) <= Self.kbSnapDistance {
                if !isKeyboardDocked {
                    ImmersiveTactileAudio.shared.playDockSnap()
                }
                isKeyboardDocked = true
                isKeyboardSnapping = true
                kbInertiaVelocity = .zero
                kbDragReleaseVelocity = .zero
                kbFacingNeedsSettling = false
            } else if !isKeyboardDocked {
                let speed = simd_length(kbDragReleaseVelocity)
                if speed > Self.dragInertiaStopSpeed {
                    kbInertiaVelocity = kbDragReleaseVelocity
                } else {
                    kbInertiaVelocity = .zero
                }
                kbFacingNeedsSettling = true
            }
        }

        dragStartPosition = nil
        dragStartGesturePoint = nil
        lastDragGesturePoint = nil
        resizeStartWidth = nil
        resizeStartGesturePoint = nil
        resizeStartCenter = nil
        kbDragStartPosition = nil
        kbDragStartGesturePoint = nil
        kbLastDragGesturePoint = nil
        kbResizeStartScale = nil
        kbResizeStartGesturePoint = nil
        isDragBarPinching = false
        isLeftResizePinching = false
        isRightResizePinching = false
        isKbDragBarPinching = false
        isKbLeftResizePinching = false
        isKbRightResizePinching = false
        isKbInSnapZone = false
        visualsNeedSettling = true

        if didResize {
            rebuildGeometryAndLayout(rebuildCollision: true, showSBSConfirm: showSBSConfirm)
        }
    }

    private func handleDragBarChanged(
        _ value: EntityTargetValue<DragGesture.Value>,
        showSBSConfirm: Bool
    ) {
        let point = value.convert(value.location3D, from: .local, to: .scene)
        let current = SIMD3<Float>(point.x, point.y, point.z)

        if dragStartPosition == nil {
            stopInertiaMotion()
            dragStartPosition = livePosition
            dragStartGesturePoint = current
            lastDragGesturePoint = current
            lastDragSampleTime = CACurrentMediaTime()
            dragReleaseVelocity = .zero
            isDragBarPinching = true
            visualsNeedSettling = true
            ImmersiveTactileAudio.shared.playGrab()
        }

        guard let startPos = dragStartPosition,
              let startGesture = dragStartGesturePoint else { return }

        let proposed = clampPosition(startPos + (current - startGesture))
        livePosition = proposed
        rigEntity.position = proposed

        let now = CACurrentMediaTime()
        if let lastPoint = lastDragGesturePoint {
            let dt = Float(max(now - lastDragSampleTime, 1e-3))
            let instantVelocity = (current - lastPoint) / dt
            dragReleaseVelocity = dragReleaseVelocity * 0.55 + instantVelocity * 0.45
        }
        lastDragGesturePoint = current
        lastDragSampleTime = now

        if let geom = planeGeometry {
            updateControlHandleLayout(for: geom)
            updateOverlayPositions(for: geom, showSBSConfirm: showSBSConfirm)
        }
    }

    private func handleResizeChanged(
        _ value: EntityTargetValue<DragGesture.Value>,
        isLeft: Bool,
        showSBSConfirm: Bool
    ) {
        let point = value.convert(value.location3D, from: .local, to: .scene)
        let current = SIMD3<Float>(point.x, point.y, point.z)

        if resizeStartWidth == nil {
            stopInertiaMotion()
            resizeStartWidth = liveWidth
            resizeStartGesturePoint = current
            resizeStartCenter = rigEntity.position(relativeTo: nil)
            isLeftResizePinching = isLeft
            isRightResizePinching = !isLeft
            visualsNeedSettling = true
            ImmersiveTactileAudio.shared.playGrab()
        }

        guard let startWidth = resizeStartWidth,
              let startPoint = resizeStartGesturePoint else { return }

        // Project 3D drag delta into the rig's local XY plane so hand depth
        // jitter never fights the resize and sensitivity stays crisp and uniform.
        let worldDelta = current - startPoint
        let localDelta = rigEntity.orientation.inverse.act(worldDelta)
        let outwardX: Float = isLeft ? -localDelta.x : localDelta.x
        let outwardY: Float = -localDelta.y

        let safeAspect = max(screenAspect, 0.2)
        let cornerDir = simd_normalize(SIMD2<Float>(1.0, safeAspect))
        let diagonalDelta = outwardX * cornerDir.x + outwardY * cornerDir.y
        let deltaWidth = (2.0 * diagonalDelta / cornerDir.x) * Self.resizeSensitivityGain

        liveWidth = min(max(startWidth + deltaWidth, Self.minWidth), Self.maxWidth)
        rebuildGeometryAndLayout(rebuildCollision: false, showSBSConfirm: showSBSConfirm)
    }

    private func handleKeyboardDragChanged(_ value: EntityTargetValue<DragGesture.Value>) {
        let point = value.convert(value.location3D, from: .local, to: .scene)
        let current = SIMD3<Float>(point.x, point.y, point.z)

        if kbDragStartPosition == nil {
            isKeyboardSnapping = false
            kbInertiaVelocity = .zero
            kbDragReleaseVelocity = .zero
            kbDragStartPosition = keyboardRigEntity.position(relativeTo: nil)
            kbDragStartGesturePoint = current
            kbLastDragGesturePoint = current
            kbLastDragSampleTime = CACurrentMediaTime()
            isKbDragBarPinching = true
            visualsNeedSettling = true
            ImmersiveTactileAudio.shared.playGrab()
        }

        guard let startPos = kbDragStartPosition,
              let startGesture = kbDragStartGesturePoint else { return }

        var proposed = clampPosition(startPos + (current - startGesture))

        // Magnetic dock & breakaway relative to the anchor directly beneath the screen.
        if let geom = planeGeometry {
            let (dockPos, dockRot, dockScale) = dockedKeyboardWorldTransform(for: geom)
            let distToDock = simd_length(proposed - dockPos)
            if isKeyboardDocked {
                if distToDock > Self.kbDetachDistance {
                    isKeyboardDocked = false
                    ImmersiveTactileAudio.shared.playDockDetach()
                } else {
                    // Gentle magnetic resistance while still inside the detach threshold.
                    proposed = dockPos + (proposed - dockPos) * 0.35
                }
            } else {
                let nowInSnapZone = distToDock <= Self.kbSnapDistance
                if nowInSnapZone && !isKbInSnapZone {
                    ImmersiveTactileAudio.shared.playDockPreview()
                }
                isKbInSnapZone = nowInSnapZone
                if distToDock < Self.kbSnapDistance * 0.65 {
                    // Soft magnetic pull as the user brings the keyboard back under the screen.
                    let pull = 1.0 - (distToDock / (Self.kbSnapDistance * 0.65))
                    proposed = proposed + (dockPos - proposed) * (pull * 0.45)
                    keyboardRigEntity.orientation = simd_slerp(keyboardRigEntity.orientation, dockRot, pull * 0.35)
                    let curScale = keyboardRigEntity.scale.x
                    keyboardRigEntity.scale = SIMD3<Float>(repeating: curScale + (dockScale - curScale) * (pull * 0.25))
                }
            }
        }

        keyboardPosition = proposed
        keyboardRigEntity.position = proposed

        let now = CACurrentMediaTime()
        if let lastPoint = kbLastDragGesturePoint {
            let dt = Float(max(now - kbLastDragSampleTime, 1e-3))
            let instantVelocity = (current - lastPoint) / dt
            kbDragReleaseVelocity = kbDragReleaseVelocity * 0.55 + instantVelocity * 0.45
        }
        kbLastDragGesturePoint = current
        kbLastDragSampleTime = now
    }

    private func handleKeyboardResizeChanged(
        _ value: EntityTargetValue<DragGesture.Value>,
        isLeft: Bool
    ) {
        let point = value.convert(value.location3D, from: .local, to: .scene)
        let current = SIMD3<Float>(point.x, point.y, point.z)

        if kbResizeStartScale == nil {
            isKeyboardSnapping = false
            kbResizeStartScale = isKeyboardDocked ? keyboardScale : keyboardRigEntity.scale.x
            kbResizeStartGesturePoint = current
            isKbLeftResizePinching = isLeft
            isKbRightResizePinching = !isLeft
            visualsNeedSettling = true
            ImmersiveTactileAudio.shared.playGrab()
        }

        guard let startScale = kbResizeStartScale,
              let startPoint = kbResizeStartGesturePoint else { return }

        let worldDelta = current - startPoint
        let localDelta = keyboardRigEntity.orientation.inverse.act(worldDelta)
        let outwardX: Float = isLeft ? -localDelta.x : localDelta.x
        let outwardY: Float = -localDelta.y

        let kbAspect = Self.kbHalfHeight / Self.kbHalfWidth
        let cornerDir = simd_normalize(SIMD2<Float>(1.0, kbAspect))
        let diagonalDelta = outwardX * cornerDir.x + outwardY * cornerDir.y
        let baseWidth = Self.kbHalfWidth * 2.0
        let deltaWorldScale = (2.0 * diagonalDelta / (baseWidth * cornerDir.x)) * 1.25

        if isKeyboardDocked, let geom = planeGeometry {
            let uiScale = max(resolvedHandleBaseScale(for: geom), 0.1)
            keyboardScale = min(max(startScale + deltaWorldScale / uiScale, Self.kbMinScale), Self.kbMaxScale)
            syncDockedKeyboardTransform(for: geom)
        } else {
            let freeScale = min(max(startScale + deltaWorldScale, Self.kbFreeMinScale), Self.kbFreeMaxScale)
            keyboardRigEntity.scale = SIMD3<Float>(repeating: freeScale)
        }
    }

    private func dockedKeyboardWorldTransform(
        for geometry: StreamVideoPlaneMesh.Geometry
    ) -> (position: SIMD3<Float>, orientation: simd_quatf, scale: Float) {
        let halfHeight = (geometry.physicalWidth * geometry.aspect) * 0.5
        let metrics = StreamVideoPlaneMesh.metrics(for: geometry)
        let centerZ: Float = metrics.radius.isFinite ? -metrics.sagitta * 0.5 : 0
        let uiScale = resolvedOverlayScale(for: geometry)
        let baseScale = resolvedHandleBaseScale(for: geometry)
        let finalScale = baseScale * keyboardScale
        let isBottomBar = StreamSettingsStore.shared.controlBarPosition == .bottom
        let barZ = centerZ + (isBottomBar ? 0.025 : 0.004) * min(uiScale, 2.5)
        let popupZ = barZ + 0.025 * min(uiScale, 2.5)
        let dragBarOffsetY: Float = isBottomBar ? 0.145 * uiScale : 0.05 * baseScale
        let localPos = SIMD3<Float>(
            0,
            -halfHeight - dragBarOffsetY - (Self.kbHalfHeight + 0.06) * finalScale,
            popupZ
        )
        let worldPos = rigEntity.position + rigEntity.orientation.act(localPos)
        let worldRot = rigEntity.orientation * Self.kbDockedTiltUpQuat
        return (worldPos, worldRot, finalScale)
    }

    private func syncDockedKeyboardTransform(for geometry: StreamVideoPlaneMesh.Geometry) {
        let (pos, rot, scale) = dockedKeyboardWorldTransform(for: geometry)
        keyboardPosition = pos
        keyboardRigEntity.position = pos
        keyboardRigEntity.orientation = rot
        keyboardRigEntity.scale = SIMD3<Float>(repeating: scale)
    }

    private func stopInertiaMotion() {
        inertiaVelocity = .zero
        dragReleaseVelocity = .zero
    }

    private func clampPosition(_ proposed: SIMD3<Float>) -> SIMD3<Float> {
        var result = proposed
        let head = headPosition
        let offset = result - head
        let dist = simd_length(offset)
        if dist > 1e-4 {
            let clampedDist = min(max(dist, Self.minDistance), Self.maxDistance)
            result = head + simd_normalize(offset) * clampedDist
        }
        return result
    }

    private func persistPosition() {
        let settings = StreamSettingsStore.shared
        settings.immersiveScreenPosX = Double(livePosition.x)
        settings.immersiveScreenPosY = Double(livePosition.y)
        settings.immersiveScreenPosZ = Double(livePosition.z)
    }

    private func persistWidth() {
        StreamSettingsStore.shared.immersiveScreenWidth = Double(liveWidth)
    }

    // MARK: - Geometry & Handle Layout

    private func rebuildGeometryAndLayout(
        rebuildCollision: Bool,
        showSBSConfirm: Bool
    ) {
        let inverseRadius = StreamVideoPlaneMesh.targetInverseRadius(for: curvatureFraction)
        let geometry = StreamVideoPlaneMesh.Geometry(
            aspect: screenAspect,
            cornerRadiusFraction: cornerRadiusFraction,
            curvatureFraction: curvatureFraction,
            physicalWidth: liveWidth,
            depthPlacement: .centered,
            inverseRadiusOverride: inverseRadius
        )
        planeGeometry = geometry

        if let host = planeHost {
            host.update(geometry)
            if screenEntity.model == nil {
                screenEntity.model = ModelComponent(mesh: host.resource, materials: currentMaterials())
            }
        } else if let host = try? StreamVideoPlaneMesh.Host(geometry: geometry) {
            planeHost = host
            screenEntity.model = ModelComponent(mesh: host.resource, materials: currentMaterials())
        } else if let fallback = try? StreamVideoPlaneMesh.makeMesh(geometry) {
            screenEntity.model = ModelComponent(mesh: fallback, materials: currentMaterials())
        }

        if rebuildCollision {
            let capturedGeometry = geometry
            screenColliderTask?.cancel()
            screenColliderTask = Task { @MainActor [weak self] in
                guard let self,
                      !Task.isCancelled,
                      let collisionMesh = try? StreamVideoPlaneMesh.makeMesh(capturedGeometry),
                      let shape = try? await ShapeResource.generateStaticMesh(from: collisionMesh),
                      !Task.isCancelled,
                      self.planeGeometry == capturedGeometry else { return }
                self.screenEntity.components.set(CollisionComponent(shapes: [shape]))
            }
        }

        updateControlHandleLayout(for: geometry)
        updateSpatialAudioSpeakerPositions(for: geometry)
        updateOverlayPositions(for: geometry, showSBSConfirm: showSBSConfirm)
    }

    /// Computes a comfortable handle scale that grows naturally with both viewing
    /// distance (constant angular gaze target) and screen size (never oversized on
    /// small screens, never tiny on giant 6–14 m walls).
    private func resolvedHandleBaseScale(for geometry: StreamVideoPlaneMesh.Geometry) -> Float {
        let dist = max(simd_length(livePosition - headPosition), Self.minDistance)
        let distanceScale = dist / 2.2
        let sizeScale = sqrt(max(geometry.physicalWidth, 0.5) / 2.4)
        let blended = max(distanceScale, sizeScale * 0.95)
        let maxForSmallScreen = max(geometry.physicalWidth * 0.85, 0.42)
        return min(max(min(blended, maxForSmallScreen), 0.42), 5.5)
    }

    /// Computes a more generous scale curve for the top control bar and
    /// floating popover panels so they stay clearly legible and proportional
    /// even when the curved screen is stretched to 5–14 m.
    private func resolvedOverlayScale(for geometry: StreamVideoPlaneMesh.Geometry) -> Float {
        let dist = max(simd_length(livePosition - headPosition), Self.minDistance)
        let distanceScale = dist / 2.0
        let sizeScale = pow(max(geometry.physicalWidth, 0.5) / 2.0, 0.72)
        let blended = max(distanceScale, sizeScale)
        let maxForSmallScreen = max(geometry.physicalWidth * 0.95, 0.50)
        return min(max(min(blended, maxForSmallScreen), 0.50), 7.5)
    }

    private func updateControlHandleLayout(for geometry: StreamVideoPlaneMesh.Geometry) {
        let halfHeight = (geometry.physicalWidth * geometry.aspect) * 0.5
        let metrics = StreamVideoPlaneMesh.metrics(for: geometry)
        let halfAngle = metrics.arcAngle * 0.5

        let centerZ: Float = metrics.radius.isFinite ? -metrics.sagitta * 0.5 : 0
        let baseScale = resolvedHandleBaseScale(for: geometry)
        let uiScale = resolvedOverlayScale(for: geometry)
        let handleFrontZ: Float = 0.012 * min(max(baseScale, 0.8), 2.5)
        let isBottomBar = StreamSettingsStore.shared.controlBarPosition == .bottom
        let dragBarY = isBottomBar
            ? -halfHeight - 0.145 * uiScale
            : -halfHeight - 0.05 * baseScale

        dragBarEntity.scale = SIMD3<Float>(repeating: baseScale * dragBarScaleFactor)
        dragBarEntity.position = SIMD3<Float>(
            0,
            dragBarY,
            centerZ + handleFrontZ
        )

        let halfChord: Float
        let cornerZ: Float
        if metrics.radius.isFinite, halfAngle > 0.0005 {
            halfChord = metrics.radius * sin(halfAngle)
            cornerZ = metrics.sagitta * 0.5 + handleFrontZ
        } else {
            halfChord = geometry.physicalWidth * 0.5
            cornerZ = handleFrontZ
        }

        let inset = 0.008 * baseScale
        leftResizeEntity.scale = SIMD3<Float>(repeating: baseScale * leftResizeScaleFactor)
        leftResizeEntity.position = SIMD3<Float>(-halfChord + inset, -halfHeight + inset, cornerZ)
        leftResizeEntity.orientation = simd_quatf(angle: halfAngle, axis: SIMD3<Float>(0, 1, 0))

        rightResizeEntity.scale = SIMD3<Float>(repeating: baseScale * rightResizeScaleFactor)
        rightResizeEntity.position = SIMD3<Float>(halfChord - inset, -halfHeight + inset, cornerZ)
        rightResizeEntity.orientation = simd_quatf(angle: -halfAngle, axis: SIMD3<Float>(0, 1, 0))
    }

    private var isMouseCapturedActive = false

    func updateOverlayPositions(
        for geometry: StreamVideoPlaneMesh.Geometry? = nil,
        showSBSConfirm: Bool,
        hasActivePanel: Bool? = nil,
        showKeyboard: Bool? = nil,
        isMouseCaptured: Bool? = nil
    ) {
        if let isMouseCaptured {
            isMouseCapturedActive = isMouseCaptured
        }
        let geom = geometry ?? planeGeometry
        guard let geom else { return }
        let halfHeight = (geom.physicalWidth * geom.aspect) * 0.5
        let metrics = StreamVideoPlaneMesh.metrics(for: geom)
        let centerZ: Float = metrics.radius.isFinite ? -metrics.sagitta * 0.5 : 0
        let frontmostScreenZ: Float = metrics.radius.isFinite ? metrics.sagitta * 0.5 : 0
        // Scale the top capsule bar and floating panels more generously with
        // screen width & viewing distance so they stay legible on giant walls.
        let uiScale = resolvedOverlayScale(for: geom)

        let isBottomBar = StreamSettingsStore.shared.controlBarPosition == .bottom
        // Keep the top capsule bar flush with the screen's top-center plane
        // (matching Mac Virtual Display), and the bottom bar slightly proud
        // above the drag bar (matching Window Mode's bottom ornament).
        let barZ = centerZ + (isBottomBar ? 0.025 : 0.004) * min(uiScale, 2.5)
        let popupZ = barZ + 0.025 * min(uiScale, 2.5)

        if let bar = controlBarAttachment {
            bar.scale = SIMD3<Float>(repeating: uiScale)
            let barY = isBottomBar
                ? -halfHeight - 0.065 * uiScale
                : halfHeight + 0.085 * uiScale
            bar.position = SIMD3<Float>(0, barY, barZ)
        }
        if let pointerSurface = pointerSurfaceAttachment {
            if isMouseCapturedActive {
                let baseAttachmentWidthMeters: Float = 1280.0 / 1360.0
                let surfaceScale = max(geom.physicalWidth / baseAttachmentWidthMeters, 0.2)
                pointerSurface.scale = SIMD3<Float>(repeating: surfaceScale)
                pointerSurface.position = SIMD3<Float>(0, 0, frontmostScreenZ + 0.004)
            } else {
                pointerSurface.scale = SIMD3<Float>(repeating: 0.001)
                pointerSurface.position = SIMD3<Float>(0, 0, centerZ - 0.5)
            }
        }
        // Dedicated floating popover panel hangs cleanly below the top control bar
        // (or rises cleanly above the bottom control bar), protruding slightly in Z.
        if let panel = panelAttachment {
            panel.scale = SIMD3<Float>(repeating: uiScale)
            let panelY = isBottomBar
                ? -halfHeight + 0.13 * uiScale
                : halfHeight - 0.13 * uiScale
            panel.position = SIMD3<Float>(0, panelY, popupZ)
            if let hasActivePanel {
                panel.isEnabled = hasActivePanel
            }
        }
        // Virtual keyboard rig: docked beneath the screen by default, or
        // free-floating wherever the user dragged it.
        if let showKeyboard {
            let wasVisible = isKeyboardVisible
            isKeyboardVisible = showKeyboard
            keyboardRigEntity.isEnabled = showKeyboard
            if showKeyboard, !wasVisible {
                isKeyboardDocked = true
                isKeyboardSnapping = false
            }
        }
        if isKeyboardVisible, isKeyboardDocked, !isKeyboardSnapping {
            syncDockedKeyboardTransform(for: geom)
        }
        if let stats = statsAttachment {
            stats.scale = SIMD3<Float>(repeating: uiScale)
            let statsY = isBottomBar
                ? halfHeight + 0.085 * uiScale
                : halfHeight + 0.195 * uiScale
            stats.position = SIMD3<Float>(0, statsY, centerZ + 0.02 * min(uiScale, 2.5))
        }
        if let confirm = sbsConfirmAttachment {
            confirm.scale = SIMD3<Float>(repeating: uiScale)
            let confirmZ = max(popupZ, 0.015 * min(uiScale, 2.5))
            confirm.position = SIMD3<Float>(0, 0, confirmZ)
            confirm.isEnabled = showSBSConfirm
        }
    }

    // MARK: - Materials & Texture Binding

    func bind(_ queue: TextureResource.DrawableQueue) {
        lastDrawableQueue = queue
        currentTexture?.replace(withDrawables: queue)
    }

    func applyScreenMaterial(isSBS: Bool, texture: TextureResource?) {
        currentIsSBS = isSBS
        currentTexture = texture
        if let queue = lastDrawableQueue {
            currentTexture?.replace(withDrawables: queue)
        }
        guard var comp = screenEntity.model else { return }
        comp.materials = currentMaterials()
        screenEntity.model = comp
    }

    func loadSBSMaterialIfNeeded(currentTexture: TextureResource?) async {
        guard sbsMaterial == nil else { return }
        do {
            var material = try await ShaderGraphMaterial(
                named: "/Root/SBSMaterial",
                from: "SBSMaterial.usda"
            )
            if #available(visionOS 27.0, *) {
                var descriptor = material.program.descriptor
                descriptor.lightingModel = .unlit(isTonemappingEnabled: false)
                if let program = try? await ShaderGraphMaterial.Program(descriptor: descriptor) {
                    material = ShaderGraphMaterial(program: program)
                }
            }
            if let texture = currentTexture {
                try material.setParameter(name: "texture", value: .textureResource(texture))
            }
            sbsMaterial = material
        } catch {
            NSLog("[Immersive] Failed to load SBS material: %@", "\(error)")
        }
    }

    private func currentMaterials() -> [any RealityKit.Material] {
        if currentIsSBS, var sbs = sbsMaterial, let texture = currentTexture {
            try? sbs.setParameter(name: "texture", value: .textureResource(texture))
            return [sbs]
        }
        if let texture = currentTexture {
            return [StreamVideoMaterialFactory.unlit(texture: texture)]
        }
        return [UnlitMaterial(color: .black, applyPostProcessToneMap: false)]
    }

    // MARK: - Head Tracking & Orientation

    var headPosition: SIMD3<Float> {
        if trackingActive,
           worldTracking.state == .running,
           let anchor = worldTracking.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()) {
            let col = anchor.originFromAnchorTransform.columns.3
            return SIMD3<Float>(col.x, col.y, col.z)
        }
        return SIMD3<Float>(0, 1.45, 0)
    }

    func startHeadTracking() async {
        guard !trackingActive, WorldTrackingProvider.isSupported else { return }
        do {
            try await arSession.run([worldTracking])
            trackingActive = true
            rigEntity.orientation = viewerFacingOrientation(for: livePosition)
        } catch {
            trackingActive = false
        }
    }

    func stopHeadTracking() {
        guard trackingActive else { return }
        trackingActive = false
        arSession.stop()
    }

    private func viewerFacingOrientation(for screenPos: SIMD3<Float>) -> simd_quatf {
        let toViewer = headPosition - screenPos
        let horizontalLen = hypot(toViewer.x, toViewer.z)
        guard horizontalLen > 1e-4 else {
            return simd_quatf(angle: 0, axis: SIMD3<Float>(0, 1, 0))
        }
        let yaw = atan2(toViewer.x, toViewer.z)
        let elevation = atan2(screenPos.y - headPosition.y, horizontalLen)
        let pitch = Self.comfortableAutoPitch(forElevation: elevation)
        let yawQuat = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
        let pitchQuat = simd_quatf(angle: pitch, axis: SIMD3<Float>(1, 0, 0))
        return yawQuat * pitchQuat
    }

    /// Native visionOS-style vertical auto-pitch with an upright comfort dead-zone
    /// and a C1-smooth ramp beyond it:
    /// - Screen between 14° below eye level and 10° above eye level stays strictly
    ///   vertical (0° pitch), matching natural seated gaze without awkward tilt.
    /// - Clearly low or high placements smoothly ramp into viewer-facing tilt
    ///   (e.g. desk/lap viewing or reclining toward the ceiling).
    private static func comfortableAutoPitch(forElevation elevation: Float) -> Float {
        let degToRad = Float.pi / 180.0
        let downDeadZone: Float = 14.0 * degToRad
        let upDeadZone: Float = 10.0 * degToRad
        let rampWidth: Float = 14.0 * degToRad
        let maxPitch: Float = 75.0 * degToRad

        let deadZone = elevation < 0 ? downDeadZone : upDeadZone
        let absElev = abs(elevation)
        guard absElev > deadZone else { return 0 }

        let excess = absElev - deadZone
        let t = min(max(excess / rampWidth, 0), 1)
        let smoothRamp = t * t * (3 - 2 * t)
        let magnitude = min(excess * smoothRamp, maxPitch)
        return elevation < 0 ? -magnitude : magnitude
    }

    // MARK: - PrismXR-style handle meshes & materials

    private static func makeHandleMaterial(white: Float, alpha: Float) -> UnlitMaterial {
        var material = UnlitMaterial(
            color: UIColor(white: CGFloat(white), alpha: CGFloat(alpha)),
            applyPostProcessToneMap: false
        )
        material.faceCulling = .none
        material.blending = .transparent(opacity: 1.0)
        return material
    }

    private static func makeDockGuideMaterial(isReadyToSnap: Bool, alpha: Float) -> UnlitMaterial {
        let color = isReadyToSnap
            ? UIColor(red: 0.48, green: 0.85, blue: 1.0, alpha: CGFloat(alpha))
            : UIColor(white: 1.0, alpha: CGFloat(alpha))
        var material = UnlitMaterial(color: color, applyPostProcessToneMap: false)
        material.faceCulling = .none
        material.blending = .transparent(opacity: 1.0)
        return material
    }

    /// Generates a flat rounded-rectangle outline ribbon mesh for the magnetic
    /// keyboard dock zone preview.
    private static func makeRoundedRectOutlineMesh(
        width: Float,
        height: Float,
        cornerRadius: Float,
        thickness: Float,
        cornerSegments: Int = 8
    ) -> MeshResource {
        var descriptor = MeshDescriptor(name: "immersive_dock_guide_outline")
        let hw = width * 0.5
        let hh = height * 0.5
        let rOuter = min(cornerRadius, min(hw, hh))
        let rInner = max(rOuter - thickness, 0.002)

        // Four corner centers (CCW starting top-right).
        let centers: [(cx: Float, cy: Float, startAngle: Float)] = [
            (hw - rOuter, hh - rOuter, 0),
            (-(hw - rOuter), hh - rOuter, Float.pi * 0.5),
            (-(hw - rOuter), -(hh - rOuter), Float.pi),
            (hw - rOuter, -(hh - rOuter), Float.pi * 1.5),
        ]

        var positions: [SIMD3<Float>] = []
        var indices: [UInt32] = []

        for corner in centers {
            for i in 0...cornerSegments {
                let angle = corner.startAngle + (Float(i) / Float(cornerSegments)) * (Float.pi * 0.5)
                let c = cos(angle)
                let s = sin(angle)
                positions.append(SIMD3<Float>(corner.cx + c * rInner, corner.cy + s * rInner, 0))
                positions.append(SIMD3<Float>(corner.cx + c * rOuter, corner.cy + s * rOuter, 0))
            }
        }

        let ringCount = positions.count / 2
        for i in 0..<ringCount {
            let next = (i + 1) % ringCount
            let in0 = UInt32(i * 2)
            let out0 = UInt32(i * 2 + 1)
            let in1 = UInt32(next * 2)
            let out1 = UInt32(next * 2 + 1)
            indices.append(contentsOf: [in0, out0, in1, out0, out1, in1])
        }

        descriptor.positions = MeshBuffer(positions)
        descriptor.primitives = .triangles(indices)
        return (try? MeshResource.generate(from: [descriptor])) ?? .generatePlane(width: width, height: height)
    }

    private static func makeRoundedDragBarMesh(width: Float, height: Float) -> MeshResource {
        var descriptor = MeshDescriptor(name: "immersive_drag_bar_capsule")
        let radius = height * 0.5
        let halfStraight = max(0, (width * 0.5) - radius)
        let segmentCount = 18

        var positions: [SIMD3<Float>] = [SIMD3<Float>(0, 0, 0)]
        var indices: [UInt32] = []

        for i in 0...segmentCount {
            let angle = (Float.pi * 0.5) - (Float(i) / Float(segmentCount)) * Float.pi
            positions.append(SIMD3<Float>(
                halfStraight + cos(angle) * radius,
                sin(angle) * radius,
                0
            ))
        }
        for i in 0...segmentCount {
            let angle = (-Float.pi * 0.5) - (Float(i) / Float(segmentCount)) * Float.pi
            positions.append(SIMD3<Float>(
                -halfStraight + cos(angle) * radius,
                sin(angle) * radius,
                0
            ))
        }

        let outerCount = UInt32(positions.count - 1)
        for i in 1...outerCount {
            let next = (i == outerCount) ? UInt32(1) : i + 1
            indices.append(contentsOf: [0, i, next])
        }

        descriptor.positions = MeshBuffer(positions)
        descriptor.primitives = .triangles(indices)
        return (try? MeshResource.generate(from: [descriptor])) ?? .generatePlane(width: width, height: height)
    }

    private static func makeCornerArcMesh(
        innerRadius: Float,
        thickness: Float,
        flipX: Bool = false,
        segments: Int = 20
    ) -> MeshResource {
        var descriptor = MeshDescriptor(name: "immersive_corner_arc_handle")
        var positions: [SIMD3<Float>] = []
        var indices: [UInt32] = []

        let outerRadius = innerRadius + thickness
        let halfThick = thickness * 0.5
        let midRadius = innerRadius + halfThick
        let sx: Float = flipX ? -1 : 1

        for i in 0...segments {
            let angle = -Float.pi / 2 + (Float(i) / Float(segments)) * (Float.pi / 2)
            positions.append(SIMD3<Float>(cos(angle) * innerRadius * sx, sin(angle) * innerRadius, 0))
            positions.append(SIMD3<Float>(cos(angle) * outerRadius * sx, sin(angle) * outerRadius, 0))
        }

        for i in 0..<segments {
            let inner0 = UInt32(i * 2)
            let outer0 = UInt32(i * 2 + 1)
            let inner1 = UInt32((i + 1) * 2)
            let outer1 = UInt32((i + 1) * 2 + 1)
            if flipX {
                indices.append(contentsOf: [inner0, inner1, outer0, outer0, inner1, outer1])
            } else {
                indices.append(contentsOf: [inner0, outer0, inner1, outer0, outer1, inner1])
            }
        }

        let bottomCapCenter = UInt32(positions.count)
        positions.append(SIMD3<Float>(0, -midRadius, 0))
        let capSegments = 8
        for i in 0...capSegments {
            let angle = Float.pi / 2 + (Float(i) / Float(capSegments)) * Float.pi
            positions.append(SIMD3<Float>(
                cos(angle) * halfThick * sx,
                -midRadius + sin(angle) * halfThick,
                0
            ))
        }
        for i in 0..<capSegments {
            let a = UInt32(i + 1)
            let b = UInt32(i + 2)
            if flipX {
                indices.append(contentsOf: [bottomCapCenter, bottomCapCenter + b, bottomCapCenter + a])
            } else {
                indices.append(contentsOf: [bottomCapCenter, bottomCapCenter + a, bottomCapCenter + b])
            }
        }
        let firstInner = UInt32(0)
        let firstOuter = UInt32(1)
        if flipX {
            indices.append(contentsOf: [
                firstInner, bottomCapCenter + 1, firstOuter,
                firstOuter, bottomCapCenter + 1, bottomCapCenter + UInt32(capSegments + 1),
                firstInner, firstOuter, bottomCapCenter + UInt32(capSegments + 1)
            ])
        } else {
            indices.append(contentsOf: [
                firstInner, firstOuter, bottomCapCenter + 1,
                firstOuter, bottomCapCenter + UInt32(capSegments + 1), bottomCapCenter + 1,
                firstOuter, firstInner, bottomCapCenter + UInt32(capSegments + 1)
            ])
        }

        let lastStripIndex = segments * 2
        let rightCapCenter = UInt32(positions.count)
        positions.append(SIMD3<Float>(midRadius * sx, 0, 0))
        for i in 0...capSegments {
            let angle = Float(i) / Float(capSegments) * Float.pi
            positions.append(SIMD3<Float>(
                (midRadius + cos(angle) * halfThick) * sx,
                sin(angle) * halfThick,
                0
            ))
        }
        for i in 0..<capSegments {
            let a = UInt32(i + 1)
            let b = UInt32(i + 2)
            if flipX {
                indices.append(contentsOf: [rightCapCenter, rightCapCenter + b, rightCapCenter + a])
            } else {
                indices.append(contentsOf: [rightCapCenter, rightCapCenter + a, rightCapCenter + b])
            }
        }
        let lastInner = UInt32(lastStripIndex)
        let lastOuter = UInt32(lastStripIndex + 1)
        if flipX {
            indices.append(contentsOf: [
                lastInner, lastOuter, rightCapCenter + UInt32(capSegments + 1),
                lastOuter, rightCapCenter + 1, rightCapCenter + UInt32(capSegments + 1),
                lastOuter, lastInner, rightCapCenter + 1
            ])
        } else {
            indices.append(contentsOf: [
                lastInner, rightCapCenter + 1, lastOuter,
                lastOuter, rightCapCenter + 1, rightCapCenter + UInt32(capSegments + 1),
                lastOuter, rightCapCenter + UInt32(capSegments + 1), lastInner
            ])
        }

        descriptor.positions = MeshBuffer(positions)
        descriptor.primitives = .triangles(indices)
        return (try? MeshResource.generate(from: [descriptor])) ?? .generatePlane(width: 0.08, height: 0.08)
    }
}

/// Synthesizes warm, low-passed visionOS-style tactile & magnetic audio cues
/// in memory (no harsh high-frequency system clicks).
@MainActor
private final class ImmersiveTactileAudio {
    static let shared = ImmersiveTactileAudio()

    private let grabData: Data
    private let previewData: Data
    private let snapData: Data
    private let detachData: Data
    private var activePlayer: AVAudioPlayer?

    private init() {
        // Soft low-pitched tactile tap (230 Hz -> 140 Hz, 30 ms)
        grabData = Self.makeToneWAV(duration: 0.032, startFreq: 230, endFreq: 140, harmonicFreq: nil, gain: 0.22)
        // Airy warm glass hover chime when entering the snap zone (390 Hz -> 520 Hz, 55 ms)
        previewData = Self.makeToneWAV(duration: 0.055, startFreq: 390, endFreq: 520, harmonicFreq: 780, gain: 0.16)
        // Satisfying warm magnetic lock thock + soft glass fifth (155 Hz + 520 Hz, 80 ms)
        snapData = Self.makeToneWAV(duration: 0.082, startFreq: 165, endFreq: 120, harmonicFreq: 520, gain: 0.28)
        // Gentle downward release pop (340 Hz -> 190 Hz, 42 ms)
        detachData = Self.makeToneWAV(duration: 0.042, startFreq: 340, endFreq: 190, harmonicFreq: nil, gain: 0.18)
    }

    func playGrab() { play(grabData) }
    func playDockPreview() { play(previewData) }
    func playDockSnap() { play(snapData) }
    func playDockDetach() { play(detachData) }

    private func play(_ data: Data) {
        guard let player = try? AVAudioPlayer(data: data) else { return }
        player.volume = 0.75
        player.prepareToPlay()
        player.play()
        activePlayer = player
    }

    private static func makeToneWAV(
        duration: Double,
        startFreq: Double,
        endFreq: Double,
        harmonicFreq: Double?,
        gain: Double
    ) -> Data {
        let sampleRate = 48_000
        let sampleCount = max(Int(duration * Double(sampleRate)), 1)
        var pcm = [Int16](repeating: 0, count: sampleCount)

        var phase = 0.0
        var harmonicPhase = 0.0
        let attackSamples = Double(sampleRate) * 0.004 // 4 ms soft attack prevents clicks

        for i in 0..<sampleCount {
            let progress = Double(i) / Double(sampleCount)
            let freq = startFreq + (endFreq - startFreq) * progress
            phase += (2.0 * .pi * freq) / Double(sampleRate)

            let attack = min(Double(i) / max(attackSamples, 1.0), 1.0)
            let decay = exp(-progress * 5.2) * (1.0 - progress)
            let env = attack * decay

            var sample = sin(phase)
            if let hFreq = harmonicFreq {
                harmonicPhase += (2.0 * .pi * hFreq) / Double(sampleRate)
                sample = sample * 0.72 + sin(harmonicPhase) * 0.28 * exp(-progress * 3.0)
            }
            let clamped = max(-1.0, min(1.0, sample * env * gain))
            pcm[i] = Int16(clamped * Double(Int16.max))
        }

        return encodeWAV(pcm: pcm, sampleRate: UInt32(sampleRate))
    }

    private static func encodeWAV(pcm: [Int16], sampleRate: UInt32) -> Data {
        let dataSize = UInt32(pcm.count * 2)
        var data = Data(capacity: 44 + Int(dataSize))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(36 + dataSize))
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))           // PCM chunk size
        appendLE(UInt16(1))            // PCM format
        appendLE(UInt16(1))            // mono
        appendLE(sampleRate)
        appendLE(sampleRate * 2)       // byte rate
        appendLE(UInt16(2))            // block align
        appendLE(UInt16(16))           // bits per sample
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        pcm.withUnsafeBufferPointer { buf in
            data.append(UnsafeBufferPointer(
                start: UnsafeRawPointer(buf.baseAddress)?.assumingMemoryBound(to: UInt8.self),
                count: Int(dataSize)
            ))
        }
        return data
    }
}

/// Lock-free PCM deinterleaver feeding RealityKit `SpatialAudioComponent`
/// speaker entities mounted directly onto the curved screen rig.
private final class ImmersiveSpatialAudioFeeder: @unchecked Sendable {
    let leftRing = AudioRingBuffer()
    let rightRing = AudioRingBuffer()
    let centerRing = AudioRingBuffer()

    private let volumeLock = OSAllocatedUnfairLock(initialState: Float(1.0))
    private var configuredSampleRate = 0
    private var leftScratch: [Float] = []
    private var rightScratch: [Float] = []
    private var centerScratch: [Float] = []

    func configure(sampleRate: Int) {
        guard sampleRate > 0, sampleRate != configuredSampleRate else { return }
        configuredSampleRate = sampleRate
        leftRing.configure(
            sampleRate: sampleRate,
            channels: 1,
            capacitySeconds: 0.100,
            primeSeconds: 0.020,
            trimAboveSeconds: 0.060,
            trimToSeconds: 0.030
        )
        rightRing.configure(
            sampleRate: sampleRate,
            channels: 1,
            capacitySeconds: 0.100,
            primeSeconds: 0.020,
            trimAboveSeconds: 0.060,
            trimToSeconds: 0.030
        )
        centerRing.configure(
            sampleRate: sampleRate,
            channels: 1,
            capacitySeconds: 0.100,
            primeSeconds: 0.020,
            trimAboveSeconds: 0.060,
            trimToSeconds: 0.030
        )
    }

    func setVolume(_ value: Float) {
        let clamped = max(0, min(1, value))
        volumeLock.withLock { $0 = clamped }
    }

    func setSuspended(_ suspended: Bool) {
        leftRing.setSuspended(suspended)
        rightRing.setSuspended(suspended)
        centerRing.setSuspended(suspended)
    }

    func ingest(
        samples: UnsafePointer<Float>,
        frames: Int,
        sampleRate: Int,
        channelCount: Int
    ) {
        guard frames > 0, channelCount > 0 else { return }
        if sampleRate != configuredSampleRate {
            configure(sampleRate: sampleRate)
        }

        if leftScratch.count < frames {
            leftScratch = [Float](repeating: 0, count: frames)
            rightScratch = [Float](repeating: 0, count: frames)
            centerScratch = [Float](repeating: 0, count: frames)
        }

        let gain = volumeLock.withLock { $0 }
        if channelCount == 1 {
            for i in 0..<frames {
                let s = samples[i] * gain
                leftScratch[i] = s
                rightScratch[i] = s
                centerScratch[i] = 0
            }
        } else if channelCount == 2 {
            for i in 0..<frames {
                let base = i * 2
                leftScratch[i] = samples[base] * gain
                rightScratch[i] = samples[base + 1] * gain
                centerScratch[i] = 0
            }
        } else if channelCount >= 6 {
            // WAVE 5.1 (FL, FR, FC, LFE, RL, RR) / 7.1 (+ SL, SR)
            let hasSide = channelCount >= 8
            for i in 0..<frames {
                let base = i * channelCount
                let fl = samples[base]
                let fr = samples[base + 1]
                let fc = samples[base + 2]
                let lfe = samples[base + 3]
                let rl = samples[base + 4]
                let rr = samples[base + 5]
                let sl = hasSide ? samples[base + 6] : 0
                let sr = hasSide ? samples[base + 7] : 0

                leftScratch[i] = max(-1.0, min(1.0, (fl + 0.707 * rl + 0.707 * sl) * gain))
                rightScratch[i] = max(-1.0, min(1.0, (fr + 0.707 * rr + 0.707 * sr) * gain))
                centerScratch[i] = max(-1.0, min(1.0, (fc + 0.707 * lfe) * gain))
            }
        } else {
            for i in 0..<frames {
                let base = i * channelCount
                leftScratch[i] = samples[base] * gain
                rightScratch[i] = samples[base + 1] * gain
                centerScratch[i] = 0
            }
        }

        leftScratch.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            leftRing.write(base, frames: frames)
        }
        rightScratch.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            rightRing.write(base, frames: frames)
        }
        if channelCount >= 6 {
            centerScratch.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                centerRing.write(base, frames: frames)
            }
        }
    }
}

/// Native visionOS-style bottom window chrome for the virtual keyboard:
/// a subtle translucent white close dot on the left paired with the drag bar
/// pill on the right in a single GPU-driven `HoverEffectGroup`.
/// Gazing at the close dot smoothly blooms it into a bright circular `×` button
/// while simultaneously retracting the left end of the drag bar pill to make room.
private struct ImmersiveKeyboardChromeBar: View {
    let isDragging: Bool
    let onClose: () -> Void
    @Namespace private var hoverNamespace

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onClose) {
                ZStack {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 28, height: 28)
                        .hoverEffect(
                            in: HoverEffectGroup(id: "kb-close", in: hoverNamespace, behavior: .preservesGroup)
                        ) { effect, isActive, _ in
                            effect.animation(.easeOut(duration: 0.2)) { content in
                                content
                                    .scaleEffect(isActive ? 1.0 : 0.56)
                                    .opacity(isActive ? 0.94 : 0.56)
                            }
                        }

                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.black.opacity(0.78))
                        .hoverEffect(
                            in: HoverEffectGroup(id: "kb-close", in: hoverNamespace, behavior: .preservesGroup)
                        ) { effect, isActive, _ in
                            effect.animation(.easeOut(duration: 0.18)) { content in
                                content
                                    .opacity(isActive ? 1.0 : 0.0)
                                    .scaleEffect(isActive ? 1.0 : 0.5)
                            }
                        }
                }
                .frame(width: 32, height: 32)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .hoverEffect(
                in: HoverEffectGroup(id: "kb-close", in: hoverNamespace, behavior: .activatesGroup)
            ) { effect, _, _ in
                effect
            }
            .accessibilityLabel(Text("Close virtual keyboard"))

            Capsule(style: .continuous)
                .fill(Color(white: 0.86))
                .frame(width: 245, height: 19)
                .opacity(isDragging ? 0.0 : 1.0)
                .hoverEffect(
                    in: HoverEffectGroup(id: "kb-close", in: hoverNamespace, behavior: .preservesGroup)
                ) { effect, isActive, _ in
                    effect.animation(.easeOut(duration: 0.2)) { content in
                        content
                            .scaleEffect(x: isActive ? 0.88 : 1.0, y: 1.0, anchor: .trailing)
                            .opacity(isActive ? 0.42 : 0.58)
                    }
                }
                .allowsHitTesting(false)
        }
    }
}

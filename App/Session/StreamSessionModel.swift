//
//  StreamSessionModel.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

import AVFoundation
import CoreMedia
import Foundation
import GameController
import Metal
import Observation
import QuartzCore
import RealityKit
import SwiftUI
import UIKit
import VideoToolbox

/// Owns one game stream: configuration, start/stop, connection callbacks,
/// input and stats.
@MainActor
@Observable
final class StreamSessionModel {
    enum Phase: Equatable {
        case idle
        case preparing
        case connecting(stage: String)
        case streaming
        case stopping
        case ended(String?)
    }

    let host: TemporaryHost
    let app: TemporaryApp
    let inputView = StreamWindowInputView()
    let keyboardInput = StreamKeyboardInput()

    /// The window plane's texture. Created for each stream with the requested
    /// resolution and pixel format; the decoder renders frames into it.
    private(set) var videoTexture: TextureResource?
    private var videoTextureWidth = 0
    let frameMailbox = StreamFrameMailbox()

    /// Set while a local 2D→3D conversion is running; the decoder reads it
    /// from its own thread through this flag.
    private let realtime3DActivation = Realtime3DActivationFlag()
    /// The decoder of the active stream, for live 3D toggles and stats.
    private(set) var activeDecoder: DrawableVideoDecoder?
    /// Experimental cinema pipeline state (`AVPlayerViewController` +
    /// `AVVideoCompositing` frame injection for Apple's Mount Hood / Thórsmörk
    /// environments with real-time reflections and low latency).
    ///
    /// Live in-session switch from the normal stream window into the
    /// `AVPlayerViewController` cinema player without reconnecting.
    private(set) var isLiveCinemaDockActive = false
    private(set) var cinemaHasVideoFrame = false
    private(set) var cinemaIsHDR = false
    let cinemaPixelBridge = CinemaPixelBufferBridge()

    func syncCinemaPictureParams(isHDR: Bool? = nil) {
        let hdr = isHDR ?? cinemaIsHDR
        let settings = StreamSettingsStore.shared
        cinemaPixelBridge.updateHDRParams(
            CinemaHDRParams(
                brightness: hdr ? settings.cinemaHDRBrightness : settings.cinemaSDRBrightness,
                contrast: hdr ? settings.cinemaHDRContrast : settings.cinemaSDRContrast,
                saturation: hdr ? settings.cinemaHDRSaturation : settings.cinemaSDRSaturation
            ),
            isHDR: hdr
        )
    }

    func setLiveCinemaDockActive(_ active: Bool) {
        guard isLiveCinemaDockActive != active else { return }
        isLiveCinemaDockActive = active
        if active {
            cinemaHasVideoFrame = false
            cinemaPixelBridge.clear()
            // Always boot AVPlayer in 2D first so AVPlayerViewController starts
            // and expands cleanly; once expanded, CinemaCompositorPlayerRepresentable
            // switches to stereo 3D automatically if videoMode == .sideBySide3D.
            cinemaPixelBridge.configureTargetFPS(
                max(StreamSettingsStore.shared.frameRate, 60),
                isStereo: false,
                isHDR: cinemaIsHDR
            )
            syncCinemaPictureParams(isHDR: cinemaIsHDR)
            activeDecoder?.setExternalPixelBufferHandler { [weak self, bridge = cinemaPixelBridge] frame, isHDR in
                switch frame {
                case .mono(let pixelBuffer):
                    bridge.deposit(pixelBuffer)
                case .stereo(let left, let right):
                    bridge.depositStereo(left: left, right: right)
                }
                Task { @MainActor [weak self] in
                    guard let self, self.isLiveCinemaDockActive else { return }
                    if self.cinemaIsHDR != isHDR {
                        self.cinemaIsHDR = isHDR
                        self.syncCinemaPictureParams(isHDR: isHDR)
                    }
                    if !self.cinemaHasVideoFrame {
                        self.cinemaHasVideoFrame = true
                    }
                }
            }
        } else {
            activeDecoder?.setExternalPixelBufferHandler(nil)
            cinemaPixelBridge.clear()
            cinemaHasVideoFrame = false
            revealControlBar()
        }
    }

    /// 2D or side-by-side 3D presentation. Runtime-only, like the mature
    /// clients: each stream starts in 2D.
    var videoMode: VideoMode = .standard2D {
        didSet {
            if videoMode != .sideBySide3D {
                showSBSConfirm = false
                // "SBS Only" is a per-viewing choice. Leaving 3D clears it so
                // the next time the card opens it offers both paths again
                // instead of silently reusing the old one.
                if StreamSettingsStore.shared.sbsOnly {
                    StreamSettingsStore.shared.sbsOnly = false
                }
            }
            let enabled = videoMode == .sideBySide3D
            let store = StreamSettingsStore.shared
            if store.stereoSBS != enabled {
                store.stereoSBS = enabled
            }
            applyVideoModeChange()
        }
    }
    /// The SBS confirmation card is showing in the stream window.
    var showSBSConfirm = false

    /// "SBS Only": show the frame's halves as they arrive and skip the
    /// on-device 2D→3D model. Stored in the settings store because the 3D
    /// settings panel offers it as a switch; turning 3D off clears it.
    var sbsOnly: Bool {
        get { StreamSettingsStore.shared.sbsOnly }
        set { StreamSettingsStore.shared.sbsOnly = newValue }
    }

    private(set) var phase: Phase = .idle
    private(set) var statsText = ""
    private(set) var isBackgrounded = false
    /// Set when the app really backgrounds; returning to the foreground then
    /// rebuilds the connection in place.
    private var needsReconnectAfterBackground = false
    private(set) var isMuted = false
    private(set) var connectionPoor = false
    var volume: Double = 1.0 {
        didSet {
            isMuted = volume <= 0
            MVSetStreamVolume(Float(volume))
        }
    }
    private var volumeBeforeMute: Double = 1.0

    private let operationQueue = OperationQueue()
    private var streamManager: StreamManager?
    private var connectionDelegate: StreamConnectionDelegate?
    private var statsTimer: Timer?
    private var started = false
    private var appListInFlight = false
    private var userInitiatedStop = false
    private var activeConfig: StreamConfiguration?

    /// Local cursor overlay shared by the input strategy and the video surface.
    let localCursor = StreamLocalCursor()
    /// HDR-mode trims shared with the decoder's render thread.
    let hdrTrim = StreamHDRTrimState()

    private var mouseStrategy: (any StreamMouseStrategy)?
    private let touchInput = StreamTouchInput()
    private(set) var isRestarting = false
    private(set) var hidesStreamChrome = false
    private(set) var isMouseCaptured = false
    private(set) var controlBarRevealNonce = 0
    private var gameControllerInteraction: GCEventInteraction?
    private var controllerSupport: ControllerSupport?
    private var controllerDelegate: StreamControllerDelegate?
    private var inputActive = false

    init(host: TemporaryHost, app: TemporaryApp) {
        self.host = host
        self.app = app
        // The persisted master switch decides how the next stream presents.
        videoMode = StreamSettingsStore.shared.stereoSBS
            ? .sideBySide3D
            : .standard2D
        hdrTrim.setSDRBrightness(Float(StreamSettingsStore.shared.hdrSdrBrightness))
        hdrTrim.setHighlightHeadroom(Float(StreamSettingsStore.shared.hdrHighlightHeadroom))
        hdrTrim.setSDRWhiteNits(Float(StreamSettingsStore.shared.hdrSdrWhiteNits))
        hdrTrim.setSaturation(Float(StreamSettingsStore.shared.hdrSaturation))
    }

    var statusText: String {
        switch phase {
        case .idle, .preparing:
            return String(localized: "Preparing stream…")
        case .connecting(let stage):
            return stage
        case .streaming:
            return ""
        case .stopping:
            return String(localized: "Disconnecting…")
        case .ended(let message):
            return message ?? String(localized: "Disconnected")
        }
    }

    var isStreaming: Bool {
        phase == .streaming
    }

    /// True once the session has ended. Connection callbacks arrive through
    /// `Task { @MainActor }`, so one queued before teardown can still run after
    /// it; they must not revive the session.
    private var hasEnded: Bool {
        if case .ended = phase { return true }
        return false
    }

    /// Width ÷ height of the picture the window shows. Packed SBS streams
    /// carry both eyes side by side, so each eye's picture is half as wide; the
    /// window locks to that per-eye aspect in 3D.
    var streamAspect: Double {
        if videoMode == .sideBySide3D, hasPackedFrame {
            return (Double(streamWidth) / 2) / Double(max(streamHeight, 1))
        }
        return Double(streamWidth) / Double(max(streamHeight, 1))
    }

    /// Host frame size for the active stream.
    var streamWidth: Int {
        Int(activeConfig?.width ?? StreamSettingsStore.shared.resolution.width)
    }
    var streamHeight: Int {
        Int(activeConfig?.height ?? StreamSettingsStore.shared.resolution.height)
    }

    /// True when the host itself sends a frame-packed side-by-side picture.
    /// 32:9 is detected automatically; "Packed SBS Input" extends that to any
    /// How the picture should be presented as side-by-side: either the host
    /// really packs two eyes, or the user chose "SBS Only". Both use the SBS
    /// material; neither runs the on-device converter.
    var isSBSStream: Bool {
        hasPackedFrame || sbsOnly
    }

    /// The host frame holds two full-aspect eyes side by side (e.g. 32:9 Full-SBS).
    /// Only active when the user chooses "SBS Only" or enables "Packed SBS Input"
    /// on a 3:1+ wide stream, so a normal 2D 32:9 ultrawide desktop can still use
    /// real-time 2D→3D at its native 32:9 aspect ratio.
    var hasPackedFrame: Bool {
        guard StreamSettingsStore.shared.packedSBSInput || sbsOnly else { return false }
        return StreamPictureGeometry.isPackedStream(
            width: streamWidth,
            height: streamHeight,
            allowWide: true
        )
    }

    /// A normal 2D stream shown as side-by-side 3D by converting it on device.
    /// "SBS Only" turns the converter off; the frame is then shown as it
    /// arrives instead of being synthesised.
    var isRealtime3DActive: Bool {
        videoMode == .sideBySide3D && !isSBSStream
    }

    /// Maps the host frame onto what the window actually shows. In side-by-side
    /// 3D the picture is one eye's half, so absolute pointer and touch input
    /// must be compressed into that half instead of stretched over the frame.
    private func makeInputSize(width: Int32, height: Int32) -> StreamInputSize {
        let hostWidth = max(width, 1)
        let hostHeight = max(height, 1)
        let isSBS = videoMode == .sideBySide3D
            && (StreamSettingsStore.shared.packedSBSInput || sbsOnly)
            && StreamPictureGeometry.isPackedStream(
                width: Int(hostWidth),
                height: Int(hostHeight),
                allowWide: true
            )
        return StreamInputSize(
            hostWidth: hostWidth,
            hostHeight: hostHeight,
            displayedWidth: isSBS ? max(hostWidth / 2, 1) : hostWidth,
            displayedHeight: hostHeight
        )
    }

    private var inputSize: StreamInputSize {
        let settings = StreamSettingsStore.shared
        return makeInputSize(
            width: activeConfig?.width ?? settings.resolution.width,
            height: activeConfig?.height ?? settings.resolution.height
        )
    }

    /// Applies the master Stereo 3D switch from the settings page to the live
    /// session.
    func setStereoSBS(_ enabled: Bool) {
        let mode: VideoMode = enabled ? .sideBySide3D : .standard2D
        guard videoMode != mode else { return }
        videoMode = mode
    }

    /// Re-applies the layout after the packed-input assertion changes.
    func refreshSBSLayout() {
        applyVideoModeChange()
    }

    /// "SBS Only" switches between the on-device converter and showing the
    /// frame's halves directly. That changes the drawable width the decoder
    /// must produce and the material the surface uses, so re-apply both and
    /// ask for a keyframe; without the request the picture keeps showing the
    /// old converted frame and looks frozen.
    func applyVideoModeAfterSBSOnlyChange() {
        guard videoMode == .sideBySide3D else { return }
        applyVideoModeChange()
    }

    /// Applies the anti-shimmer (mipmap) option to the live decoder.
    func setAntiShimmerMipmaps(_ enabled: Bool) {
        activeDecoder?.setMipmappedOutput(enabled)
    }

    /// Feeds the live HDR SDR-brightness trim to the decoder.
    func setHDRSdrBrightness(_ value: Float) {
        hdrTrim.setSDRBrightness(value)
    }

    /// Feeds the live HDR highlight headroom (tone-map peak) to the decoder.
    func setHDRHighlightHeadroom(_ value: Float) {
        hdrTrim.setHighlightHeadroom(value)
    }

    /// Feeds the host SDR white point (nits) used to normalise PQ content.
    func setHDRSdrWhiteNits(_ value: Float) {
        hdrTrim.setSDRWhiteNits(value)
    }

    /// Fine saturation calibration for the HDR presentation path.
    func setHDRSaturation(_ value: Float) {
        hdrTrim.setSaturation(value)
    }

    /// Measures the host SDR white point from the next PQ frame. Show a
    /// full-screen SDR white image on the host before calling this.
    func calibrateHDRWhite() {
        NSLog("[Stream] HDR white calibration requested")
        activeDecoder?.requestHDRWhiteSample()
    }

    /// Reconciles the stream with the current display mode: local 2D→3D needs
    /// a double-width texture and the decoder's stereo output.
    private func applyVideoModeChange() {
        let active = isRealtime3DActive
        realtime3DActivation.isActive = active
        refreshInputSize()

        guard let config = activeConfig else { return }
        let desiredWidth = max(1, Int(config.width) * (active ? 2 : 1))
        let needsTexture = videoTextureWidth != desiredWidth
        if needsTexture {
            prepareVideoTexture(for: config)
            frameMailbox.clear()
        }
        NSLog(
            "[Stream] 3D=%@ texture %dx%d (was %d) needsTexture=%d",
            active ? "on" : "off", desiredWidth, Int(config.height),
            videoTextureWidth, needsTexture ? 1 : 0
        )
        activeDecoder?.setStereoOutputEnabled(active, forceReattach: needsTexture)
        if isStreaming {
            LiRequestIdrFrame()
        }
    }

    private func refreshInputSize() {
        guard inputActive else { return }
        let size = inputSize
        touchInput.updateStreamSize(size)
        mouseStrategy?.updateStreamSize(size)
    }

    func toggleMute() {
        if volume > 0 {
            volumeBeforeMute = volume
            volume = 0
        } else {
            volume = volumeBeforeMute > 0 ? volumeBeforeMute : 1
        }
    }

    /// The renderer sizes its texture from the requested stream resolution, so
    /// wait until the window exists before connecting.
    func startWhenReady() async {
        guard !started else { return }
        started = true
        await start()
    }

    func stop() {
        guard !userInitiatedStop else { return }
        userInitiatedStop = true

        switch phase {
        case .ended, .stopping:
            return
        default:
            break
        }

        phase = .stopping
        // Stop GPU submission before the asynchronous connection teardown.
        activeDecoder?.setRenderingPaused(true)
        teardownInput()

        guard let manager = streamManager else {
            finish(message: nil)
            return
        }
        streamManager = nil

        // StreamManager/Connection serialize LiStopConnection against a later
        // LiStartConnection with Connection's static initLock. No extra gate or
        // watchdog is needed.
        manager.stopStream(completion: { [weak self] in
            Task { @MainActor in
                self?.finish(message: nil)
            }
        })
    }

    /// Rebuilds the connection in place, keeping the stream window and its
    /// chrome. Used when a setting that only applies at connect time changes.
    func restart(forceLaunch: Bool = false) async {
        guard !isRestarting, !userInitiatedStop else { return }
        isRestarting = true
        defer { isRestarting = false }

        phase = .preparing
        teardownInput(preserveMouse: true)
        statsTimer?.invalidate()
        statsTimer = nil
        statsText = ""
        connectionPoor = false
        showSBSConfirm = false
        frameMailbox.clear()
        videoTexture = nil
        videoTextureWidth = 0
        activeDecoder?.setExternalPixelBufferHandler(nil)
        activeDecoder = nil
        isLiveCinemaDockActive = false
        cinemaHasVideoFrame = false
        cinemaIsHDR = false
        cinemaPixelBridge.clear()
        StreamAudioRenderer.setExternalPCMHandler(nil)
        realtime3DActivation.isActive = false

        let manager = streamManager
        streamManager = nil
        connectionDelegate = nil

        if let manager {
            await withCheckedContinuation { continuation in
                manager.stopStream {
                    continuation.resume()
                }
            }
        }

        guard !userInitiatedStop else { return }
        phase = .idle
        started = false
        await start(forceLaunch: forceLaunch)
    }

    /// Only a real `.background` scene transition pauses rendering and input;
    /// `.unattached` and `.foregroundInactive` (focus changes) stay active.
    static func isBackgrounded(for activationState: UIScene.ActivationState) -> Bool {
        activationState == .background
    }

    /// Called from the stream scene when visionOS backgrounds or foregrounds the window.
    func setBackgrounded(_ backgrounded: Bool) {
        guard isBackgrounded != backgrounded else { return }
        NSLog("[Stream] setBackgrounded(%d) phase=%@", backgrounded ? 1 : 0, String(describing: phase))
        isBackgrounded = backgrounded

        // Gate the audio unit on the app's active state, not just the stream
        // state. A suspended process (or one halted in the debugger) cannot
        // run teardown, so the render callback must already be silent.
        MVSetStreamAudioActive(!backgrounded)

        if backgrounded {
            // Metal rejects command buffers submitted from the background, so
            // stop GPU work immediately even if the connection is still up.
            needsReconnectAfterBackground = true
            activeDecoder?.setRenderingPaused(true)
            // A window scene that is still being created reports `.background`
            // once before it activates. When that happens the stream is still
            // `.preparing`, and tearing the input stack down here used to strand
            // the session: the foreground path below only rebuilt input for
            // `.streaming` and `.connecting`, so nothing was built again — no
            // strategy, no GCEventInteraction, no pointer interaction — and
            // clicks on the picture did nothing until the app was relaunched.
            // Stop forwarding instead; the stack survives and is re-activated
            // on foreground.
            if phase == .preparing || phase == .idle {
                NSLog("[Stream] backgrounded while starting up; kept the input stack")
                inputView.releaseHeldKeys()
                touchInput.cancelAll()
                mouseStrategy?.setActive(false)
            } else {
                teardownInput()
            }
            return
        }

        activeDecoder?.setRenderingPaused(false)
        switch phase {
        case .preparing, .streaming, .connecting:
            if let config = activeConfig {
                setupInput(config: config)
            }
            if phase != .preparing {
                // Frames were dropped while paused; the next one must be a keyframe.
                LiRequestIdrFrame()
            }
        default:
            break
        }
    }

    /// Re-establishes the stream after the app returns from the background.
    /// visionOS suspends the process while another immersive app is running,
    /// so the host usually drops the session; the window stays open and the
    /// connection is rebuilt in place.
    /// Waits briefly for the host's termination callback, then rebuilds the
    /// connection after a real background. A phase that still says streaming
    /// or connecting is not trustworthy after suspension, so it is rebuilt
    /// too instead of risking a silent dead connection.
    func scheduleReconnectAfterBackgroundIfNeeded() {
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            reconnectAfterBackgroundIfNeeded()
        }
    }

    func reconnectAfterBackgroundIfNeeded() {
        guard !isBackgrounded, needsReconnectAfterBackground else { return }
        needsReconnectAfterBackground = false
        guard !userInitiatedStop, !isRestarting else { return }

        switch phase {
        case .ended, .streaming, .connecting:
            Task { await restart() }
        default:
            break
        }
    }

    // MARK: - Start

    private func start(forceLaunch: Bool = false) async {
        guard streamManager == nil, !userInitiatedStop else { return }

        phase = .preparing
        connectionPoor = false
        isLiveCinemaDockActive = false
        cinemaHasVideoFrame = false
        cinemaIsHDR = false
        cinemaPixelBridge.clear()
        let config = makeConfiguration(forceLaunch: forceLaunch)
        activeConfig = config
        StreamAudioRenderer.setExternalPCMHandler(nil)
        realtime3DActivation.isActive = isRealtime3DActive
        prepareVideoTexture(for: config)
        setupInput(config: config)
        MVSetStreamVolume(Float(volume))
        MVSetStreamSpatialAudio(StreamSettingsStore.shared.spatialAudio)

        let delegate = StreamConnectionDelegate()
        delegate.onStage = { [weak self] stage in
            Task { @MainActor in
                guard let self, !self.hasEnded else { return }
                if case .streaming = self.phase {
                    return
                }
                self.phase = .connecting(stage: stage)
            }
        }
        delegate.onSetHdrMode = { [weak self] enabled in
            Task { @MainActor in
                guard let self, !self.hasEnded else { return }
                // The host reports its desktop HDR state here. The read-only
                // switch mirrors it: Sunshine only streams HDR when the host
                // desktop is HDR, so this is the state the user needs to see.
                if StreamSettingsStore.shared.hdrEnabled != enabled {
                    StreamSettingsStore.shared.hdrEnabled = enabled
                }
                NSLog("[Stream] host reported HDR state=%d", enabled ? 1 : 0)
            }
        }
        delegate.onConnectionStatus = { [weak self] status in
            Task { @MainActor in
                guard let self, !self.hasEnded else { return }
                self.connectionPoor = (status == Int32(CONN_STATUS_POOR))
            }
        }
        delegate.onConnected = { [weak self] in
            Task { @MainActor in
                guard let self, !self.hasEnded else { return }
                self.controllerSupport?.connectionEstablished()
                if case .connecting = self.phase {
                    self.phase = .connecting(stage: String(localized: "Connected"))
                }
            }
        }
        delegate.onFirstFrame = { [weak self] in
            Task { @MainActor in
                guard let self, !self.hasEnded, self.streamManager != nil else { return }
                self.phase = .streaming
                self.refreshChromeVisibility()
                self.startStatsTimer()
            }
        }
        delegate.onTerminated = { [weak self] code in
            Task { @MainActor in
                self?.handleTermination(code)
            }
        }
        delegate.onLaunchFailed = { [weak self] message in
            Task { @MainActor in
                self?.finishAfterTeardown(message: message)
            }
        }
        delegate.onStageFailed = { [weak self] stage, code, _ in
            Task { @MainActor in
                self?.finishAfterTeardown(message: String(format: String(localized: "%@ failed (%d)"), stage, code))
            }
        }
        delegate.onRumble = { [weak self] controller, low, high in
            Task { @MainActor in
                self?.controllerSupport?.rumble(controller, lowFreqMotor: low, highFreqMotor: high)
            }
        }
        delegate.onRumbleTriggers = { [weak self] controller, left, right in
            Task { @MainActor in
                self?.controllerSupport?.rumbleTriggers(controller, leftTrigger: left, rightTrigger: right)
            }
        }
        delegate.onSetMotionEventState = { [weak self] controller, motionType, rate in
            Task { @MainActor in
                self?.controllerSupport?.setMotionEventState(controller, motionType: motionType, reportRateHz: rate)
            }
        }
        delegate.onSetControllerLed = { [weak self] controller, r, g, b in
            Task { @MainActor in
                self?.controllerSupport?.setControllerLed(controller, r: r, g: g, b: b)
            }
        }

        connectionDelegate = delegate
        guard let texture = videoTexture else {
            finish(message: String(localized: "Could not start the stream."))
            return
        }
        let hdr = StreamSettingsStore.shared.hdrEnabled
        let mipmappedOutput = StreamSettingsStore.shared.antiShimmerMipmaps
        let useFramePacing = config.useFramePacing
        let activation = realtime3DActivation
        let hdrTrimState = hdrTrim
        let initialAspect = Float(streamAspect)
        guard let manager = StreamManager(
            config: config,
            rendererProvider: { [weak self] in
                let decoder = DrawableVideoDecoder(
                    texture: texture,
                    callbacks: delegate,
                    aspectRatio: initialAspect,
                    useFramePacing: useFramePacing,
                    enableHDR: hdr,
                    hdrSettingsProvider: { [trim = hdrTrimState] in
                        HDRParams(
                            boost: 1.0,
                            contrast: 1.0,
                            saturation: trim.saturationSnapshot,
                            brightness: 0.0,
                            pqExposure: 1.0,
                            mode: 0,
                            sdrBrightness: trim.sdrSnapshot,
                            edrHeadroom: trim.headroomSnapshot,
                            sdrWhiteNits: trim.sdrWhiteSnapshot
                        )
                    },
                    enhancementsProvider: nil,
                    realtime3DSettingsProvider: {
                        Realtime3DSettingsStore.shared.settings(active: activation.isActive)
                    },
                    mipmappedOutput: mipmappedOutput,
                    callbackToRender: { [weak self] queue, _, _ in
                        self?.frameMailbox.deposit(queue)
                    }
                )
                // Must be set before setup(): it decides the initial queue width.
                decoder.setStereoOutputEnabled(self?.isRealtime3DActive ?? false)
                decoder.setRenderingPaused(self?.isBackgrounded ?? false)
                decoder.onHDRWhiteSample = { [weak self] nits in
                    Task { @MainActor in
                        NSLog("[Stream] HDR white measured: %.1f nit", nits)
                        StreamSettingsStore.shared.hdrSdrWhiteNits = Double(nits)
                        self?.setHDRSdrWhiteNits(nits)
                    }
                }
                self?.activeDecoder = decoder
                return decoder
            },
            connectionCallbacks: delegate
        ) else {
            finish(message: String(localized: "Could not start the stream."))
            return
        }
        streamManager = manager
        operationQueue.addOperation(manager)

    }

    private func handleTermination(_ code: Int32) {
        if userInitiatedStop {
            finish(message: nil)
            return
        }
        // A terminated connection ends the stream and reports the error. The
        // StreamManager must still be stopped so LiStopConnection releases the
        // core's static state for the next stream.
        finishAfterTeardown(message: code == 0
            ? nil
            : String(format: String(localized: "Connection lost (%d)"), code))
    }

    private func finishAfterTeardown(message: String?) {
        let manager = streamManager
        streamManager = nil
        finish(message: message)
        manager?.stopStream(completion: nil)
    }

    // MARK: - Configuration

    private func makeConfiguration(forceLaunch: Bool = false) -> StreamConfiguration {
        let settings = StreamSettingsStore.shared
        let config = StreamConfiguration()
        config.host = host.activeAddress ?? host.address ?? ""
        config.httpsPort = host.httpsPort
        config.appID = app.id ?? ""
        config.appName = app.name ?? ""
        config.serverCert = host.serverCert
        config.serverCodecModeSupport = host.serverCodecModeSupport

        config.width = settings.resolution.width
        config.height = settings.resolution.height
        config.frameRate = Int32(settings.frameRate)
        config.bitRate = Int32(settings.bitrateMbps * 1000)
        config.useFramePacing = settings.framePacing
        config.forceLaunch = forceLaunch
        config.playAudioOnPC = settings.playAudioOnPC
        config.optimizeGameSettings = settings.optimizeGameSettings
        config.swapABXYButtons = settings.swapABXY
        config.multiController = settings.multiController
        config.gamepadMask = Int32(ControllerSupport.getConnectedGamepadMask(config))
        config.audioConfiguration = audioConfiguration(for: settings)
        config.supportedVideoFormats = preferredVideoFormats(settings: settings)

        return config
    }

    private func prepareVideoTexture(for config: StreamConfiguration) {
        // Local 2D→3D packs both eyes into one double-width frame.
        let multiplier = isRealtime3DActive ? 2 : 1
        let width = max(1, Int(config.width) * multiplier)
        let height = max(1, Int(config.height))
        videoTextureWidth = width
        // The drawable is always EDR-capable: the render path follows the
        // stream's actual colorspace, so a host HDR toggle must not require a
        // new texture. SDR is linearised and gamut-mapped by the shader.
        let bytesPerPixel = 8
        let pixelFormat: MTLPixelFormat = .rgba16Float
        do {
            videoTexture = try TextureResource(
                dimensions: .dimensions(width: width, height: height),
                format: .raw(pixelFormat: pixelFormat),
                contents: .init(
                    mipmapLevels: [
                        .mip(
                            data: Data(count: bytesPerPixel * width * height),
                            bytesPerRow: bytesPerPixel * width
                        )
                    ]
                )
            )
        } catch {
            NSLog("%@", "[Stream] Failed to create video texture \(width)x\(height): \(error)")
            videoTexture = try? TextureResource(
                dimensions: .dimensions(width: 1, height: 1),
                format: .raw(pixelFormat: .rgba16Float),
                contents: .init(mipmapLevels: [.mip(data: Data(count: 8), bytesPerRow: 8)])
            )
        }
    }

    private func preferredVideoFormats(settings: StreamSettingsStore) -> Int32 {
        let hevcSupported = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        let av1Supported = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)

        // The client always advertises the HDR decode capability. The host
        // decides whether the stream is HDR from its own desktop state; the
        // client follows the format that actually arrives, and the HDR switch
        // is a read-only mirror of the host state.
        let hostMask = UInt32(truncatingIfNeeded: host.serverCodecModeSupport)
        let hostHEVCMain10 = (hostMask & UInt32(SCM_HEVC_MAIN10)) != 0
        let hdrCapable = settings.codec.supportsHDR && hostHEVCMain10

        // H.264 has no 10-bit profile. Keep it as an SDR fallback; HDR-capable
        // clients advertise Main10 alongside it and let the host choose.
        var formats: Int32 = Int32(VIDEO_FORMAT_H264)

        switch settings.codec {
        case .auto:
            if hevcSupported {
                formats |= Int32(VIDEO_FORMAT_H265)
                if hdrCapable {
                    formats |= Int32(VIDEO_FORMAT_H265_MAIN10)
                }
            }
            // AV1 Main10 is not advertised on visionOS: VTIsHardwareDecodeSupported
            // is per-codec, not per-profile, and the Vision Pro AV1 decoder was
            // observed freezing on an HDR Main10 stream. Keep AV1 for SDR only.
            if av1Supported {
                formats |= Int32(VIDEO_FORMAT_AV1_MAIN8)
            }
        case .h264:
            break
        case .hevc:
            if hevcSupported {
                formats |= Int32(VIDEO_FORMAT_H265)
                if hdrCapable {
                    formats |= Int32(VIDEO_FORMAT_H265_MAIN10)
                }
            }
        case .av1:
            if av1Supported {
                formats |= Int32(VIDEO_FORMAT_AV1_MAIN8)
            }
            // HEVC is a fallback when the host or client cannot do AV1.
            if hevcSupported {
                formats |= Int32(VIDEO_FORMAT_H265)
                if hdrCapable {
                    formats |= Int32(VIDEO_FORMAT_H265_MAIN10)
                }
            }
        }

        NSLog("[Stream] HDR host=%d capable=%d codec=%@ hostMask=0x%x formats=0x%x",
              settings.hdrEnabled ? 1 : 0,
              hdrCapable ? 1 : 0,
              settings.codec.rawValue,
              hostMask,
              formats)
        return formats
    }

    private func audioConfiguration(for settings: StreamSettingsStore) -> Int32 {
        // Request the user's selected layout and let AVAudioEngine downmix if
        // the current route has fewer channels, like the mature clients. Only
        // "Auto" follows the current hardware channel count.
        switch settings.audioMode {
        case .auto:
            let maxChannels = StreamSettingsStore.maximumOutputChannels
            if maxChannels >= 8 {
                return Int32(MVAudioConfiguration71())
            }
            if maxChannels >= 6 {
                return Int32(MVAudioConfiguration51())
            }
            return Int32(MVAudioConfigurationStereo())
        case .stereo:
            return Int32(MVAudioConfigurationStereo())
        case .surround51:
            return Int32(MVAudioConfiguration51())
        case .surround71:
            return Int32(MVAudioConfiguration71())
        }
    }

    // MARK: - Input

    private func setupInput(config: StreamConfiguration) {
        if inputActive {
            // A restart keeps the same view and window, so the input stack is
            // still alive; only the stream geometry changed.
            let size = makeInputSize(width: config.width, height: config.height)
            touchInput.updateStreamSize(size)
            mouseStrategy?.updateStreamSize(size)
            mouseStrategy?.setActive(!isBackgrounded)
            NSLog("[Stream] setupInput kept the existing input stack")
            return
        }
        inputActive = true

        // Receive raw gamepad events instead of letting visionOS turn them into
        // gaze/pinch events on the focused view.
        let gameController = GCEventInteraction()
        gameController.handledEventTypes = .gamepad
        gameController.receivesEventsInView = false
        inputView.addInteraction(gameController)
        gameControllerInteraction = gameController
        NSLog(
            "[Stream] setupInput view=%@ window=%@ interaction=%@",
            mvLogPointer(inputView), mvLogPointer(inputView.window), mvLogPointer(gameController)
        )
        // The interaction above was added while the view had no window, and a
        // view that is moved between containers inside the same window never
        // fires didMoveToWindow again. Bind it on the first layout that happens
        // with a window attached.
        inputView.needsInteractionAttach = true
        inputView.onAttachedToWindow = { [weak self] in
            NSLog(
                "[Stream] onAttachedToWindow fired interaction=%@",
                mvLogPointer(self?.gameControllerInteraction)
            )
            guard let self, let interaction = self.gameControllerInteraction else { return }
            self.inputView.removeInteraction(interaction)
            self.inputView.addInteraction(interaction)
            NSLog("[Stream] controller interaction bound after layout in a window")
        }
        // A restarted stream gets a fresh window scene. Re-register the
        // interaction once the view is actually hosted, or the pointer/mouse
        // subsystem keeps talking to the scene that no longer exists and no
        // GCMouse event ever arrives.
        inputView.onMovedToWindow = { [weak self] in
            NSLog(
                "[Stream] onMovedToWindow fired interaction=%@",
                mvLogPointer(self?.gameControllerInteraction)
            )
            guard let self, let interaction = self.gameControllerInteraction else { return }
            self.inputView.removeInteraction(interaction)
            self.inputView.addInteraction(interaction)
            NSLog("[Stream] controller interaction re-attached to the window")
        }

        let size = makeInputSize(width: config.width, height: config.height)
        touchInput.updateStreamSize(size)
        inputView.directTouchDelegate = touchInput
        inputView.onDirectTouchBegan = { [weak self] in
            self?.handleScreenTouchBegan()
        }

        let settings = StreamSettingsStore.shared
        inputView.setTouchpadMode(settings.mouseInputMode == .touchpad)
        let strategy: any StreamMouseStrategy = TouchscreenGCMouseStrategy(localCursor: localCursor)
        mouseStrategy = strategy
        strategy.start(
            view: inputView,
            mode: settings.mouseMode,
            size: size,
            active: !isBackgrounded
        )
        strategy.onCaptureChanged = { [weak self] _ in
            self?.refreshChromeVisibility()
        }
        refreshChromeVisibility()

        let delegate = StreamControllerDelegate()
        delegate.onExitRequested = { [weak self] in
            Task { @MainActor in
                self?.stop()
            }
        }
        controllerDelegate = delegate
        controllerSupport = ControllerSupport(config: config, delegate: delegate)
    }

    // MARK: - Window chrome and mouse capture

    /// Re-evaluate whether the control ornament and system overlays should be
    /// hidden. The mouse captures on a click on the picture, so chrome hides
    /// only while a capture is active.
    func refreshChromeVisibility() {
        let settings = StreamSettingsStore.shared
        let captured = mouseStrategy?.isCaptured ?? false
        isMouseCaptured = captured
        touchInput.setSuppressRestoreTap(settings.suppressRestoreTap)
        touchInput.setChromeHidden(captured)
        inputView.setTouchpadMode(settings.mouseInputMode == .touchpad)
        inputView.setTouchpadSuppressRestoreTap(settings.suppressRestoreTap)
        inputView.setTouchpadChromeHidden(captured)

        let shouldHide = settings.hideChromeDuringMouseInput && captured && isStreaming
        guard shouldHide != hidesStreamChrome else { return }
        hidesStreamChrome = shouldHide
        NSLog("[Stream] mouse captured=%d chrome hidden=%d", captured ? 1 : 0, shouldHide ? 1 : 0)
    }

    /// Handles a direct gaze/finger touch on the stream surface: releases mouse
    /// capture and pulses the control bar visible when auto-hide is enabled.
    func handleScreenTouchBegan() {
        if mouseStrategy?.isCaptured ?? false {
            exitMouseCapture()
        }
        if StreamSettingsStore.shared.autoHideControls {
            revealControlBar()
        }
    }

    /// Releases mouse capture when the user gaze-taps the picture, and keeps
    /// that contact from also clicking the host.
    func exitMouseCapture() {
        guard let strategy = mouseStrategy, strategy.isCaptured else { return }
        if StreamSettingsStore.shared.suppressRestoreTap {
            touchInput.suppressNextContact()
            inputView.suppressNextTouchpadTap()
        }
        strategy.setCaptured(false)
    }

    /// Pulses the control bar visible (resetting the gaze-linked auto-hide delay).
    func revealControlBar() {
        controlBarRevealNonce &+= 1
    }

    /// Routes a 3D curved-mesh spatial pinch contact directly to the host.
    func handleSpatialTouch(
        id: SpatialEventCollection.Event.ID,
        phase: SpatialEventCollection.Event.Phase,
        normalizedUV: SIMD2<Float>
    ) {
        if phase == .active {
            handleScreenTouchBegan()
        }
        if StreamSettingsStore.shared.mouseInputMode == .touchpad {
            inputView.handleSpatialTouchpadEvent(id: id, phase: phase, normalizedUV: normalizedUV)
        } else {
            touchInput.handleSpatialEvent(id: id, phase: phase, normalizedUV: normalizedUV)
        }
    }

    /// Enters mouse capture when a pointer click hits the curved 3D collider.
    func enterMouseCaptureFromCurvedPointer() {
        mouseStrategy?.setCaptured(true)
    }

    /// Applies a mouse tracking mode change to the live strategy.
    func setMouseMode(_ mode: MouseTrackingMode) {
        mouseStrategy?.setTrackingMode(mode)
    }

    /// Applies the ABXY swap without reconnecting.
    func setSwapABXY(_ swap: Bool) {
        controllerSupport?.applySwapABXYButtons(swap)
    }

    private func teardownInput(preserveMouse: Bool = false) {
        guard inputActive else { return }
        NSLog("[Stream] teardownInput preserveMouse=%d", preserveMouse ? 1 : 0)
        if preserveMouse {
            // A restart rebuilds the connection but not the window or the
            // input view. Tearing the strategy down and building a new one on
            // the same view leaves the system routing events to an interaction
            // that no longer exists, so keep it.
            inputView.releaseHeldKeys()
            touchInput.cancelAll()
            // Drop capture and any held button; the reconnect starts fresh and
            // the next click should capture again.
            mouseStrategy?.setActive(false)
            hidesStreamChrome = false
            NSLog("[Stream] teardownInput preserved the mouse strategy")
            return
        }
        inputActive = false

        inputView.releaseHeldKeys()
        touchInput.setChromeHidden(false)
        touchInput.cancelAll()
        inputView.directTouchDelegate = nil
        inputView.onDirectTouchBegan = nil
        inputView.onMovedToWindow = nil
        inputView.onAttachedToWindow = nil
        inputView.needsInteractionAttach = false
        mouseStrategy?.stop()
        mouseStrategy = nil
        hidesStreamChrome = false
        isMouseCaptured = false
        controllerSupport?.cleanup()
        controllerSupport = nil
        controllerDelegate = nil

        if let gameControllerInteraction {
            NSLog(
                "[Stream] GCEventInteraction removed %@ from view=%@",
                mvLogPointer(gameControllerInteraction), mvLogPointer(inputView)
            )
            inputView.removeInteraction(gameControllerInteraction)
            self.gameControllerInteraction = nil
        }
    }

    // MARK: - Teardown and stats

    private func finish(message: String?) {
        teardownInput()
        statsTimer?.invalidate()
        statsTimer = nil
        streamManager = nil
        connectionDelegate = nil
        statsText = ""
        connectionPoor = false
        showSBSConfirm = false
        realtime3DActivation.isActive = false
        activeDecoder?.setExternalPixelBufferHandler(nil)
        activeDecoder = nil
        isLiveCinemaDockActive = false
        cinemaHasVideoFrame = false
        cinemaIsHDR = false
        cinemaPixelBridge.clear()
        StreamAudioRenderer.setExternalPCMHandler(nil)
        frameMailbox.clear()
        videoTexture = nil
        if case .ended = phase { return }
        phase = .ended(message)
    }

    private func startStatsTimer() {
        guard statsTimer == nil else { return }
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let manager = self.streamManager else { return }
                guard StreamSettingsStore.shared.showStats else {
                    if !self.statsText.isEmpty {
                        self.statsText = ""
                    }
                    return
                }
                var text = manager.getStatsOverlayText() ?? ""
                if let report = self.activeDecoder?.hdrFormatReport(), !report.isEmpty {
                    text += "\n" + report
                }
                if self.isRealtime3DActive,
                   let report = self.activeDecoder?.realtime3DReport() {
                    let inferMS = (report.inferenceSeconds ?? 0) * 1000
                    text += String(
                        format: "\n3D: depth age %d fr | stride %d | infer %.1f ms | synth %.1f ms",
                        report.depthAgeFrames, report.depthStride,
                        inferMS, report.synthesisSeconds * 1000
                    )
                }
                // Publishing an unchanged string still invalidates the stream
                // window's body, so compare first.
                if self.statsText != text {
                    self.statsText = text
                }
            }
        }
    }



}

/// Forwards ConnectionCallbacks (delivered on core threads) as closures.
final class StreamConnectionDelegate: NSObject, ConnectionCallbacks {
    var onStage: ((String) -> Void)?
    var onConnected: (() -> Void)?
    var onFirstFrame: (() -> Void)?
    var onTerminated: ((Int32) -> Void)?
    var onLaunchFailed: ((String) -> Void)?
    var onStageFailed: ((String, Int32, Int32) -> Void)?
    var onConnectionStatus: ((Int32) -> Void)?
    var onRumble: ((UInt16, UInt16, UInt16) -> Void)?
    var onRumbleTriggers: ((UInt16, UInt16, UInt16) -> Void)?
    var onSetMotionEventState: ((UInt16, UInt8, UInt16) -> Void)?
    var onSetControllerLed: ((UInt16, UInt8, UInt8, UInt8) -> Void)?
    /// The host reported that its desktop switched into or out of HDR.
    var onSetHdrMode: ((Bool) -> Void)?

    func stageStarting(_ stageName: UnsafePointer<CChar>!) {
        guard let stageName else { return }
        onStage?(String(cString: stageName))
    }

    func stageComplete(_ stageName: UnsafePointer<CChar>!) {}

    func stageFailed(_ stageName: UnsafePointer<CChar>!, withError errorCode: Int32, portTestFlags: Int32) {
        onStageFailed?(stageName.map { String(cString: $0) } ?? "Connection", errorCode, portTestFlags)
    }

    func connectionStarted() {
        onConnected?()
    }

    func connectionTerminated(_ errorCode: Int32) {
        onTerminated?(errorCode)
    }

    func launchFailed(_ message: String!) {
        onLaunchFailed?(message ?? String(localized: "Failed to launch the app."))
    }

    func videoContentShown() {
        onFirstFrame?()
    }

    func rumble(_ controllerNumber: UInt16, lowFreqMotor: UInt16, highFreqMotor: UInt16) {
        onRumble?(controllerNumber, lowFreqMotor, highFreqMotor)
    }

    func connectionStatusUpdate(_ status: Int32) {
        onConnectionStatus?(status)
    }

    func setHdrMode(_ enabled: Bool) {
        onSetHdrMode?(enabled)
    }

    func rumbleTriggers(_ controllerNumber: UInt16, leftTrigger: UInt16, rightTrigger: UInt16) {
        onRumbleTriggers?(controllerNumber, leftTrigger, rightTrigger)
    }

    func setMotionEventState(_ controllerNumber: UInt16, motionType: UInt8, reportRateHz: UInt16) {
        onSetMotionEventState?(controllerNumber, motionType, reportRateHz)
    }

    func setControllerLed(_ controllerNumber: UInt16, r: UInt8, g: UInt8, b: UInt8) {
        onSetControllerLed?(controllerNumber, r, g, b)
    }
}

final class StreamControllerDelegate: NSObject, ControllerSupportDelegate {
    var onExitRequested: (() -> Void)?

    func gamepadPresenceChanged() {}

    func mousePresenceChanged() {}

    func streamExitRequested() {
        onExitRequested?()
    }
}

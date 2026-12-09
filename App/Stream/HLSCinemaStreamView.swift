//
//  HLSCinemaStreamView.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

import AVFoundation
import AVKit
import CoreImage
import CoreMedia
import CoreVideo
import Metal
import SwiftUI
import UIKit
import VideoToolbox

// MARK: - Live HDR Adjustment Processor for AVVideoCompositing

struct CinemaHDRParams: Equatable, Sendable {
    var brightness: Double = 1.0
    var contrast: Double = 1.0
    var saturation: Double = 1.0

    var isIdentity: Bool {
        abs(brightness - 1.0) < 0.005
            && abs(contrast - 1.0) < 0.005
            && abs(saturation - 1.0) < 0.005
    }
}

/// Optional GPU CoreImage pass applied inside `CinemaPixelBufferBridge` only when
/// the user explicitly adjusts picture sliders inside AVPlayer's tab. At defaults
/// (1.0 / 1.0 / 1.0), frames pass through 100% zero-copy untouched so AVPlayer
/// preserves exact native HDR10 / SDR colors.
private final class CinemaHDRProcessor: @unchecked Sendable {
    private let lock = NSLock()
    private var ciContext: CIContext?
    private var pool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0
    private var poolIsHDR = false

    func processIfNeeded(_ source: CVPixelBuffer, params: CinemaHDRParams, isHDR: Bool) -> CVPixelBuffer {
        // DrawableVideoDecoder decodes SDR streams into 64RGBAHalf (linear float)
        // or Lossless_32BGRA (for AV1). AVVideoCompositing misinterprets raw
        // 64RGBAHalf as extended/overexposed SDR unless converted to standard
        // 32BGRA Rec.709 first. Standard 10-bit PQ / 8-bit NV12 / 32BGRA pass
        // through zero-copy when picture sliders are at defaults.
        let pf = CVPixelBufferGetPixelFormatType(source)
        let needsFormatConversion = (pf == kCVPixelFormatType_64RGBAHalf || pf == kCVPixelFormatType_Lossless_32BGRA)
        guard needsFormatConversion || !params.isIdentity else { return source }
        lock.lock()
        defer { lock.unlock() }

        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        guard width > 0, height > 0 else { return source }

        let context = ensureContextLocked()
        guard let output = dequeueBufferLocked(width: width, height: height, isHDR: isHDR) else {
            return source
        }

        let gain = CGFloat(max(0.4, min(2.5, params.brightness)))
        var image = CIImage(cvPixelBuffer: source)
        if abs(gain - 1.0) > 0.002 {
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: gain, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: gain, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: gain, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
        }
        if abs(params.contrast - 1.0) > 0.002 {
            // In extended linear working space, CIColorControls pivots around 0.5
            // (far above linear mid-gray 0.18) and crushes shadows; CIGammaAdjust
            // applies a smooth, clip-free contrast curve across both SDR and HDR.
            image = image.applyingFilter("CIGammaAdjust", parameters: [
                "inputPower": params.contrast,
            ])
        }
        if abs(params.saturation - 1.0) > 0.002 {
            image = image.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: params.saturation,
            ])
        }

        let targetColorSpace: CGColorSpace? = isHDR
            ? CGColorSpace(name: CGColorSpace.itur_2100_PQ)
            : CGColorSpace(name: CGColorSpace.sRGB)

        context.render(
            image,
            to: output,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            colorSpace: targetColorSpace
        )

        applyColorAttachments(to: output, isHDR: isHDR)
        return output
    }

    /// Splits a single side-by-side (SBS) `CVPixelBuffer` into left and right
    /// eye `CVPixelBuffer`s, preserving the true 16:9 aspect ratio for both
    /// Full-SBS (32:9) and Half-SBS (16:9) sources.
    func splitSBS(_ source: CVPixelBuffer, params: CinemaHDRParams, isHDR: Bool) -> (CVPixelBuffer, CVPixelBuffer)? {
        lock.lock()
        defer { lock.unlock() }

        let fullWidth = CVPixelBufferGetWidth(source)
        let fullHeight = CVPixelBufferGetHeight(source)
        let eyeWidth = fullWidth / 2
        let isFullSBS = Double(fullWidth) / Double(max(fullHeight, 1)) > 2.6
        let eyeHeight = isFullSBS ? fullHeight : (fullHeight / 2)
        guard eyeWidth > 0, eyeHeight > 0 else { return nil }

        let context = ensureContextLocked()
        guard let leftOutput = dequeueBufferLocked(width: eyeWidth, height: eyeHeight, isHDR: isHDR),
              let rightOutput = dequeueBufferLocked(width: eyeWidth, height: eyeHeight, isHDR: isHDR) else {
            return nil
        }

        var image = CIImage(cvPixelBuffer: source)
        if !params.isIdentity {
            let gain = CGFloat(max(0.4, min(2.5, params.brightness)))
            if abs(gain - 1.0) > 0.002 {
                image = image.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: gain, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: gain, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: gain, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                ])
            }
            if abs(params.contrast - 1.0) > 0.002 {
                image = image.applyingFilter("CIGammaAdjust", parameters: [
                    "inputPower": params.contrast,
                ])
            }
            if abs(params.saturation - 1.0) > 0.002 {
                image = image.applyingFilter("CIColorControls", parameters: [
                    kCIInputSaturationKey: params.saturation,
                ])
            }
        }

        let targetColorSpace: CGColorSpace? = isHDR
            ? CGColorSpace(name: CGColorSpace.itur_2100_PQ)
            : CGColorSpace(name: CGColorSpace.sRGB)
        let eyeBounds = CGRect(x: 0, y: 0, width: eyeWidth, height: eyeHeight)
        let yScale: CGFloat = isFullSBS ? 1.0 : 0.5

        var leftImage = image.cropped(to: CGRect(x: 0, y: 0, width: eyeWidth, height: fullHeight))
        var rightImage = image
            .cropped(to: CGRect(x: eyeWidth, y: 0, width: eyeWidth, height: fullHeight))
            .transformed(by: CGAffineTransform(translationX: -CGFloat(eyeWidth), y: 0))

        if !isFullSBS {
            leftImage = leftImage.transformed(by: CGAffineTransform(scaleX: 1.0, y: yScale))
            rightImage = rightImage.transformed(by: CGAffineTransform(scaleX: 1.0, y: yScale))
        }

        context.render(leftImage, to: leftOutput, bounds: eyeBounds, colorSpace: targetColorSpace)
        context.render(rightImage, to: rightOutput, bounds: eyeBounds, colorSpace: targetColorSpace)

        applyColorAttachments(to: leftOutput, isHDR: isHDR)
        applyColorAttachments(to: rightOutput, isHDR: isHDR)
        return (leftOutput, rightOutput)
    }

    private func applyColorAttachments(to output: CVPixelBuffer, isHDR: Bool) {
        if isHDR {
            CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
            CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        } else {
            CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
            CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        }
    }

    private func ensureContextLocked() -> CIContext {
        if let ciContext { return ciContext }
        let workingCS = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)
        var options: [CIContextOption: Any] = [
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false,
        ]
        if let workingCS {
            options[.workingColorSpace] = workingCS
        }
        let created: CIContext
        if let device = MTLCreateSystemDefaultDevice() {
            created = CIContext(mtlDevice: device, options: options)
        } else {
            created = CIContext(options: options)
        }
        ciContext = created
        return created
    }

    private func dequeueBufferLocked(width: Int, height: Int, isHDR: Bool) -> CVPixelBuffer? {
        if pool == nil || poolWidth != width || poolHeight != height || poolIsHDR != isHDR {
            let pixelFormat: OSType = isHDR
                ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                : kCVPixelFormatType_32BGRA
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            var newPool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &newPool)
            pool = newPool
            poolWidth = width
            poolHeight = height
            poolIsHDR = isHDR
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess else {
            return nil
        }
        return buffer
    }
}

// MARK: - Shared Decoded Frame Mailbox & Async Request Queue

/// Thread-safe bridge coordinating freshly decoded `IOSurface`-backed
/// `CVPixelBuffer` frames with asynchronous `AVAsynchronousVideoCompositionRequest`s.
///
/// Instead of handing the same stale frame to all 4–6 requests in an `AVPlayer`
/// lookahead burst, pending requests wait for distinct consecutive decoded frames
/// (with a short static-screen fallback timeout so `AVPlayer` never stalls).
final class CinemaPixelBufferBridge: @unchecked Sendable {
    private enum ComposedFrame {
        case mono(CVPixelBuffer)
        case stereo(left: CVPixelBuffer, right: CVPixelBuffer)
    }

    private struct PendingRequest {
        let request: AVAsynchronousVideoCompositionRequest
        let enqueuedAt: CFAbsoluteTime
    }

    private static let leftEyeTags: [CMTag] = [
        .stereoView(.leftEye),
        .projectionType(.rectangular),
        .videoLayerID(0),
    ]
    private static let rightEyeTags: [CMTag] = [
        .stereoView(.rightEye),
        .projectionType(.rectangular),
        .videoLayerID(1),
    ]

    private let lock = NSLock()
    private let timerQueue = DispatchQueue(label: "com.moonlightvision.cinema.bridge.timer", qos: .userInteractive)
    private var fallbackTimer: DispatchSourceTimer?

    private var latestFrame: ComposedFrame?
    private var unreadFrames: [ComposedFrame] = []
    private var pendingRequests: [PendingRequest] = []
    private var fallbackTimeoutSeconds: Double = 0.025
    private var expectsStereoOutput = false
    private var isClosed = true
    private var hdrParams = CinemaHDRParams()
    private var hdrEnabled = false
    private let hdrProcessor = CinemaHDRProcessor()

    private var decodedCount: Int = 0
    private var composedFreshCount: Int = 0
    private var composedRepeatCount: Int = 0
    private var lastLogTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()

    func updateHDRParams(_ params: CinemaHDRParams, isHDR: Bool) {
        lock.lock()
        hdrParams = params
        hdrEnabled = isHDR
        lock.unlock()
    }

    func configureTargetFPS(_ fps: Int, isStereo: Bool = false, isHDR: Bool = false) {
        let clamped = max(30, min(fps, 120))
        lock.lock()
        isClosed = false
        // Tight fallback (~1 frame period) keeps AVPlayer's 2x lookahead queue
        // fed without stalling while still prioritizing fresh decoded frames.
        fallbackTimeoutSeconds = max(0.008, 1.0 / Double(clamped))
        hdrEnabled = isHDR
        if expectsStereoOutput != isStereo {
            expectsStereoOutput = isStereo
            unreadFrames.removeAll()
            latestFrame = nil
        }
        lock.unlock()
    }

    func deposit(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()
        let currentHDRParams = hdrParams
        let currentIsHDR = hdrEnabled
        let wantStereo = expectsStereoOutput
        lock.unlock()

        let composed: ComposedFrame
        if wantStereo {
            if let (left, right) = hdrProcessor.splitSBS(pixelBuffer, params: currentHDRParams, isHDR: currentIsHDR) {
                composed = .stereo(left: left, right: right)
            } else {
                let processed = hdrProcessor.processIfNeeded(pixelBuffer, params: currentHDRParams, isHDR: currentIsHDR)
                composed = .stereo(left: processed, right: processed)
            }
        } else {
            let processed = hdrProcessor.processIfNeeded(pixelBuffer, params: currentHDRParams, isHDR: currentIsHDR)
            composed = .mono(processed)
        }

        enqueueOrFinish(composed)
    }

    func depositStereo(left: CVPixelBuffer, right: CVPixelBuffer) {
        lock.lock()
        let currentHDRParams = hdrParams
        let currentIsHDR = hdrEnabled
        let wantStereo = expectsStereoOutput
        lock.unlock()

        let composed: ComposedFrame
        if wantStereo {
            let processedLeft = hdrProcessor.processIfNeeded(left, params: currentHDRParams, isHDR: currentIsHDR)
            let processedRight = hdrProcessor.processIfNeeded(right, params: currentHDRParams, isHDR: currentIsHDR)
            composed = .stereo(left: processedLeft, right: processedRight)
        } else {
            let processedLeft = hdrProcessor.processIfNeeded(left, params: currentHDRParams, isHDR: currentIsHDR)
            composed = .mono(processedLeft)
        }

        enqueueOrFinish(composed)
    }

    private func enqueueOrFinish(_ composed: ComposedFrame) {
        var requestToFinish: AVAsynchronousVideoCompositionRequest?
        var stereoMode = false

        lock.lock()
        stereoMode = expectsStereoOutput
        // Drop mismatched frame shapes during a 2D <-> 3D composition switch.
        let matchesMode: Bool = switch composed {
        case .mono: !stereoMode
        case .stereo: stereoMode
        }
        guard matchesMode else {
            lock.unlock()
            return
        }

        latestFrame = composed
        decodedCount += 1

        if !pendingRequests.isEmpty {
            requestToFinish = pendingRequests.removeFirst().request
            composedFreshCount += 1
            if pendingRequests.isEmpty {
                stopFallbackTimerLocked()
            }
        } else {
            // Keep only the single newest unread frame so latency never accumulates.
            unreadFrames = [composed]
        }
        maybeLogCadenceLocked()
        lock.unlock()

        if let requestToFinish {
            Self.finishRequest(requestToFinish, with: composed)
        }
    }

    func handleCompositionRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        var immediateFrame: ComposedFrame?
        var shouldCancel = false

        lock.lock()
        if isClosed {
            shouldCancel = true
        } else if !unreadFrames.isEmpty {
            immediateFrame = unreadFrames.removeFirst()
            composedFreshCount += 1
        } else {
            // Even if latestFrame is nil (e.g. right after entering 3D mode),
            // queue the request while open so the very next decoded stereo
            // frame fulfills it instead of stalling AVPlayer startup.
            pendingRequests.append(PendingRequest(request: request, enqueuedAt: CFAbsoluteTimeGetCurrent()))
            startFallbackTimerLocked()
        }
        maybeLogCadenceLocked()
        lock.unlock()

        if let immediateFrame {
            Self.finishRequest(request, with: immediateFrame)
            return
        }
        if shouldCancel {
            request.finishCancelledRequest()
        }
    }

    func cancelPendingRequests() {
        lock.lock()
        let toCancel = pendingRequests
        pendingRequests.removeAll(keepingCapacity: true)
        stopFallbackTimerLocked()
        lock.unlock()

        for pending in toCancel {
            pending.request.finishCancelledRequest()
        }
    }

    func clear() {
        lock.lock()
        isClosed = true
        let toCancel = pendingRequests
        pendingRequests.removeAll()
        unreadFrames.removeAll()
        latestFrame = nil
        decodedCount = 0
        composedFreshCount = 0
        composedRepeatCount = 0
        lastLogTime = CFAbsoluteTimeGetCurrent()
        stopFallbackTimerLocked()
        lock.unlock()

        for pending in toCancel {
            pending.request.finishCancelledRequest()
        }
    }

    private func startFallbackTimerLocked() {
        guard fallbackTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now() + .milliseconds(4), repeating: .milliseconds(4))
        timer.setEventHandler { [weak self] in
            self?.drainExpiredRequests()
        }
        fallbackTimer = timer
        timer.resume()
    }

    private func stopFallbackTimerLocked() {
        fallbackTimer?.cancel()
        fallbackTimer = nil
    }

    private func drainExpiredRequests() {
        let now = CFAbsoluteTimeGetCurrent()
        var expiredToFinish: [(AVAsynchronousVideoCompositionRequest, ComposedFrame)] = []

        lock.lock()
        let timeout = fallbackTimeoutSeconds
        if let fallback = latestFrame {
            // Only release at most one expired request per tick so we don't
            // flood AVPlayer's lookahead buffer with duplicate copies.
            if let first = pendingRequests.first, (now - first.enqueuedAt) >= timeout {
                pendingRequests.removeFirst()
                expiredToFinish.append((first.request, fallback))
                composedRepeatCount += 1
            }
        }
        if pendingRequests.isEmpty {
            stopFallbackTimerLocked()
        }
        maybeLogCadenceLocked()
        lock.unlock()

        for (request, frame) in expiredToFinish {
            Self.finishRequest(request, with: frame)
        }
    }

    private static func finishRequest(_ request: AVAsynchronousVideoCompositionRequest, with frame: ComposedFrame) {
        switch frame {
        case .mono(let buffer):
            request.finish(withComposedVideoFrame: buffer)
        case .stereo(let left, let right):
            let taggedBuffers: [CMTaggedDynamicBuffer] = [
                CMTaggedDynamicBuffer(unsafeBuffer: CMTaggedBuffer(tags: leftEyeTags, pixelBuffer: left)),
                CMTaggedDynamicBuffer(unsafeBuffer: CMTaggedBuffer(tags: rightEyeTags, pixelBuffer: right)),
            ]
            request.finish(withComposedTaggedBuffers: taggedBuffers)
        }
    }

    private func maybeLogCadenceLocked() {
        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - lastLogTime
        guard elapsed >= 2.0 else { return }
        let decFPS = Double(decodedCount) / elapsed
        let freshFPS = Double(composedFreshCount) / elapsed
        let repeatFPS = Double(composedRepeatCount) / elapsed
        let pendingCount = pendingRequests.count
        decodedCount = 0
        composedFreshCount = 0
        composedRepeatCount = 0
        lastLogTime = now
        NSLog(
            "[CinemaCompositor] cadence decoded=%.1f fps fresh=%.1f fps repeat=%.1f fps pending=%d",
            decFPS,
            freshFPS,
            repeatFPS,
            pendingCount
        )
    }
}

// MARK: - Low-Latency VideoToolbox Renderer

/// Limelight `AnyVideoDecoderRenderer` that decodes incoming H.264/HEVC/AV1
/// frames directly with `VTDecompressionSession` and deposits the resulting
/// `IOSurface`-backed `CVPixelBuffer`s into `CinemaPixelBufferBridge`.
@objc final class CinemaCompositorVideoRenderer: NSObject, AnyVideoDecoderRenderer, @unchecked Sendable {
    private let callbacks: ConnectionCallbacks
    private let bridge: CinemaPixelBufferBridge
    private let onFirstFrame: @MainActor @Sendable (Bool) -> Void
    private let samplePacker = StreamSampleBufferPacker()
    private let lock = NSLock()

    private var videoFormat: Int32 = 0
    private var videoWidth = 0
    private var videoHeight = 0
    private var frameRate = 60
    private var stopped = false

    private var formatDesc: CMVideoFormatDescription?
    private var decompressionSession: VTDecompressionSession?
    private var masteringDisplayColorVolume: Data?
    private var contentLightLevelInfo: Data?
    private var cachedColorDescription: String?
    private var currentIsHDR = false
    private var basePTSUs: Int64?
    private var lastIDRRequestWallTime: CFAbsoluteTime = 0
    private var didShowFirstFrame = false
    private var pullThread: Thread?

    init(
        callbacks: ConnectionCallbacks,
        bridge: CinemaPixelBufferBridge,
        onFirstFrame: @MainActor @Sendable @escaping (Bool) -> Void
    ) {
        self.callbacks = callbacks
        self.bridge = bridge
        self.onFirstFrame = onFirstFrame
        super.init()
    }

    func setup(withVideoFormat videoFormat: Int32, width videoWidth: Int32, height videoHeight: Int32, frameRate: Int32) {
        lock.lock()
        self.videoFormat = videoFormat
        self.videoWidth = Int(videoWidth)
        self.videoHeight = Int(videoHeight)
        self.frameRate = max(Int(frameRate), 1)
        self.stopped = false
        self.basePTSUs = nil
        self.didShowFirstFrame = false
        lock.unlock()
        NSLog("[CinemaCompositor] setup format=0x%x %dx%d@%d", videoFormat, videoWidth, videoHeight, frameRate)
    }

    func start() {
        let thread = Thread { [weak self] in
            self?.runPullLoop()
        }
        thread.name = "com.moonlightvision.cinema.compositor.pull"
        thread.qualityOfService = .userInteractive

        lock.lock()
        let shouldStart = !stopped && pullThread == nil
        if shouldStart {
            pullThread = thread
        }
        lock.unlock()

        if shouldStart {
            thread.start()
        }
        LiRequestIdrFrame()
    }

    func stop() {
        lock.lock()
        stopped = true
        let hadPullThread = pullThread != nil
        pullThread = nil
        let session = decompressionSession
        decompressionSession = nil
        formatDesc = nil
        samplePacker.removeAllParameterSets()
        lock.unlock()

        if hadPullThread {
            LiWakeWaitForVideoFrame()
        }
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        bridge.clear()
    }

    private var isStoppedFlag: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func runPullLoop() {
        while !isStoppedFlag {
            var handle: VIDEO_FRAME_HANDLE?
            var du: PDECODE_UNIT?
            guard LiWaitForNextVideoFrame(&handle, &du) else {
                break
            }
            guard let handle, let du else { continue }
            if isStoppedFlag {
                LiCompleteVideoFrame(handle, DR_OK)
                break
            }
            let result = DrSubmitDecodeUnit(du)
            LiCompleteVideoFrame(handle, result)
        }
    }

    func setHdrMode(_ enabled: Bool) {
        let displayMetadata = HDRParsingUtils.parseHDRDisplayMetadata(enabled)
        let lightMetadata = HDRParsingUtils.parseHDRLightMetadata(enabled)

        lock.lock()
        let changed = (masteringDisplayColorVolume != displayMetadata) || (contentLightLevelInfo != lightMetadata)
        masteringDisplayColorVolume = displayMetadata
        contentLightLevelInfo = lightMetadata
        lock.unlock()

        if changed {
            LiRequestIdrFrame()
        }
    }

    func getColorDescription() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return cachedColorDescription
    }

    @discardableResult
    @objc(submitDecodeBuffer:length:bufferType:decodeUnit:)
    func submitDecodeBuffer(
        _ dataPtr: UnsafeMutablePointer<UInt8>!,
        length: Int32,
        bufferType: Int32,
        decode decodeUnit: PDECODE_UNIT!
    ) -> Int32 {
        lock.lock()
        if stopped {
            lock.unlock()
            if bufferType == BUFFER_TYPE_PICDATA, let dataPtr {
                free(dataPtr)
            }
            return DR_OK
        }
        let currentVideoFormat = videoFormat
        let mdcv = masteringDisplayColorVolume
        let clli = contentLightLevelInfo
        lock.unlock()

        let isIDR = decodeUnit.pointee.frameType == FRAME_TYPE_IDR
        if isIDR, bufferType != BUFFER_TYPE_PICDATA {
            if bufferType == BUFFER_TYPE_VPS
                || bufferType == BUFFER_TYPE_SPS
                || bufferType == BUFFER_TYPE_PPS {
                samplePacker.appendParameterSet(dataPtr, length: length)
            }
            return DR_OK
        }

        guard bufferType == BUFFER_TYPE_PICDATA, let dataPtr, length > 0 else {
            if bufferType == BUFFER_TYPE_PICDATA, let dataPtr {
                free(dataPtr)
            }
            return DR_OK
        }

        var currentFormatDesc: CMVideoFormatDescription?
        var activeSession: VTDecompressionSession?
        var isHDR = false

        if isIDR {
            let rebuilt = samplePacker.recreateFormatDescriptionForIDR(
                videoFormat: currentVideoFormat,
                dataPtr: dataPtr,
                length: length,
                masteringDisplayColorVolume: mdcv,
                contentLightLevelInfo: clli
            )
            if let rebuilt {
                let (descText, pqHDR) = Self.describeFormat(rebuilt)
                let newSession = recreateDecompressionSession(for: rebuilt, isHDR: pqHDR)
                lock.lock()
                let oldSession = decompressionSession
                formatDesc = rebuilt
                decompressionSession = newSession
                cachedColorDescription = descText
                currentIsHDR = pqHDR
                currentFormatDesc = rebuilt
                activeSession = newSession
                isHDR = pqHDR
                lock.unlock()
                if let oldSession, oldSession !== newSession {
                    VTDecompressionSessionInvalidate(oldSession)
                }
            }
        } else {
            lock.lock()
            currentFormatDesc = formatDesc
            activeSession = decompressionSession
            isHDR = currentIsHDR
            lock.unlock()
        }

        guard let currentFormatDesc, let activeSession else {
            free(dataPtr)
            requestIDRThrottled()
            return DR_NEED_IDR
        }

        let rawPTSUs = Int64(decodeUnit.pointee.presentationTimeUs)
        let relPTSUs: Int64
        lock.lock()
        if let base = basePTSUs {
            relPTSUs = max(0, rawPTSUs - base)
        } else {
            basePTSUs = rawPTSUs
            relPTSUs = 0
        }
        lock.unlock()

        let pts = CMTime(value: relPTSUs, timescale: 1_000_000)
        guard let sampleBuffer = samplePacker.createSampleBuffer(
            videoFormat: currentVideoFormat,
            dataPtr: dataPtr,
            length: Int(length),
            formatDesc: currentFormatDesc,
            presentationTime: pts,
            isSyncFrame: isIDR
        ) else {
            requestIDRThrottled()
            return DR_NEED_IDR
        }

        var decodedOK = false
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            activeSession,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: nil
        ) { [bridge] status, _, imageBuffer, _, _ in
            guard status == noErr, let pixelBuffer = imageBuffer else { return }
            bridge.deposit(pixelBuffer)
            decodedOK = true
        }

        if decodeStatus != noErr {
            NSLog("[CinemaCompositor] VTDecode failed status=%d", decodeStatus)
            requestIDRThrottled()
            return DR_NEED_IDR
        }

        if decodedOK {
            var notifyFirstFrame = false
            lock.lock()
            if !didShowFirstFrame {
                didShowFirstFrame = true
                notifyFirstFrame = true
            }
            lock.unlock()
            if notifyFirstFrame {
                let hdrFlag = isHDR
                Task { @MainActor [callbacks, onFirstFrame] in
                    callbacks.videoContentShown()
                    onFirstFrame(hdrFlag)
                }
            }
        }

        return DR_OK
    }

    private func recreateDecompressionSession(
        for desc: CMVideoFormatDescription,
        isHDR: Bool
    ) -> VTDecompressionSession? {
        let pixelFormat: OSType = isHDR
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        let destAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let decoderSpec: [String: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: true,
        ]

        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: desc,
            decoderSpecification: decoderSpec as CFDictionary,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        if status != noErr || session == nil {
            NSLog("[CinemaCompositor] VTDecompressionSessionCreate failed status=%d", status)
            return nil
        }
        if let session {
            VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        }
        return session
    }

    private func requestIDRThrottled() {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let shouldRequest = (now - lastIDRRequestWallTime) > 0.75
        if shouldRequest {
            lastIDRRequestWallTime = now
        }
        lock.unlock()
        if shouldRequest {
            LiRequestIdrFrame()
        }
    }

    private static func describeFormat(_ desc: CMVideoFormatDescription) -> (String, Bool) {
        let dims = CMVideoFormatDescriptionGetDimensions(desc)
        let transfer = CMFormatDescriptionGetExtension(
            desc,
            extensionKey: kCMFormatDescriptionExtension_TransferFunction
        ) as? String ?? "SDR"
        let isPQ = transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
        return ("\(dims.width)×\(dims.height) \(isPQ ? "HDR10" : "SDR")", isPQ)
    }
}

// MARK: - Custom AVVideoCompositing Frame Injector

private final class CinemaVideoCompositionInstruction: NSObject, AVVideoCompositionInstructionProtocol, NSCopying, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing: Bool = false
    /// Must be `true` so AVFoundation invokes `startVideoCompositionRequest`
    /// on every `frameDuration` tick (60/90/120 Hz) regardless of dummy track fps.
    let containsTweening: Bool = true
    /// `nil` skips decoding the dummy video track entirely.
    let requiredSourceTrackIDs: [NSValue]? = nil
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid

    let bridge: CinemaPixelBufferBridge

    init(timeRange: CMTimeRange, bridge: CinemaPixelBufferBridge) {
        self.timeRange = timeRange
        self.bridge = bridge
        super.init()
    }

    func copy(with zone: NSZone? = nil) -> Any {
        self
    }
}

@objc final class CinemaFrameInjectorCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    private static let supportedFormats: [OSType] = [
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_32BGRA,
    ]

    private let bridgeLock = NSLock()
    private weak var activeBridge: CinemaPixelBufferBridge?

    var sourcePixelBufferAttributes: [String: any Sendable]? {
        [
            kCVPixelBufferPixelFormatTypeKey as String: Self.supportedFormats,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
    }

    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [
            kCVPixelBufferPixelFormatTypeKey as String: Self.supportedFormats,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
    }

    var supportsWideColorSourceFrames: Bool { true }
    var supportsHDRSourceFrames: Bool { true }
    var canConformColorOfSourceFrames: Bool { true }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ asyncVideoCompositionRequest: AVAsynchronousVideoCompositionRequest) {
        guard let instruction = asyncVideoCompositionRequest.videoCompositionInstruction as? CinemaVideoCompositionInstruction else {
            asyncVideoCompositionRequest.finishCancelledRequest()
            return
        }
        bridgeLock.lock()
        activeBridge = instruction.bridge
        bridgeLock.unlock()
        instruction.bridge.handleCompositionRequest(asyncVideoCompositionRequest)
    }

    func cancelAllPendingVideoCompositionRequests() {
        bridgeLock.lock()
        let bridge = activeBridge
        bridgeLock.unlock()
        bridge?.cancelPendingRequests()
    }
}

// MARK: - Silent Looping Dummy Carrier Asset

private enum DummyCinemaCarrierGenerator {
    static func ensureCarrierURL() async -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mv-cinema-carrier-24h.mp4")

        if FileManager.default.fileExists(atPath: url.path) {
            return url
        }

        return await Task.detached(priority: .userInitiated) {
            generateCarrierMP4(at: url) ? url : nil
        }.value
    }

    private static func generateCarrierMP4(at url: URL) -> Bool {
        let width = 64
        let height = 36
        // 24-hour carrier with just 2 keyframes: AVVideoCompositing uses
        // containsTweening=true and requiredSourceTrackIDs=nil, so it ticks at
        // 120 Hz for 12 continuous hours (at 2x) without AVPlayerLooper ever
        // advancing items or dismissing open custom info panels.
        let durationSeconds: Int64 = 86_400
        let tempURL = url.appendingPathExtension("tmp")
        try? FileManager.default.removeItem(at: tempURL)

        guard let writer = try? AVAssetWriter(outputURL: tempURL, fileType: .mp4) else {
            return false
        }

        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 32_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264BaselineAutoLevel,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false

        let pixelAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: pixelAttrs
        )

        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)

        guard let pool = adaptor.pixelBufferPool else {
            writer.cancelWriting()
            return false
        }

        var sharedBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &sharedBuffer) == kCVReturnSuccess,
              let pixelBuffer = sharedBuffer else {
            writer.cancelWriting()
            return false
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            memset(base, 0, CVPixelBufferGetBytesPerRow(pixelBuffer) * height)
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        let timestamps = [
            CMTime(value: 0, timescale: 1),
            CMTime(value: durationSeconds, timescale: 1),
        ]
        for pts in timestamps {
            while !input.isReadyForMoreMediaData {
                Thread.sleep(forTimeInterval: 0.002)
            }
            if !adaptor.append(pixelBuffer, withPresentationTime: pts) {
                writer.cancelWriting()
                return false
            }
        }

        input.markAsFinished()
        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting {
            semaphore.signal()
        }
        semaphore.wait()

        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }
        try? FileManager.default.removeItem(at: url)
        do {
            try FileManager.default.moveItem(at: tempURL, to: url)
            return true
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }
    }
}

// MARK: - SwiftUI Cinema Stream View

/// Experimental cinema mode hosting `AVPlayerViewController` driven by a custom
/// `AVVideoCompositing` frame injector (`CinemaFrameInjectorCompositor`).
/// Injects decoded `CVPixelBuffer` frames directly into `AVPlayer` so Apple's
/// Mount Hood / Thórsmörk environments dock the giant screen with live water
/// reflections and lighting—without HLS segment buffering latency.
struct HLSCinemaStreamView: View {
    @Bindable private var presentation = StreamPresentation.shared
    @Environment(\.dismissWindow) private var dismissWindow

    let model: StreamSessionModel
    let onExit: () -> Void
    let onOpenSettings: () -> Void
    var onReturnToWindow: (() -> Void)? = nil

    @State private var showRestartPrompt = false
    @State private var interactionNonce = 0
    @State private var showsNativeControls = true

    private var isEnded: Bool {
        if case .ended = model.phase { return true }
        return false
    }

    private var isStreamReady: Bool {
        model.isStreaming && model.cinemaHasVideoFrame && !isEnded
    }

    var body: some View {
        ZStack {
            CinemaCompositorPlayerRepresentable(
                bridge: model.cinemaPixelBridge,
                width: max(model.streamWidth, 1280),
                height: max(model.streamHeight, 720),
                fps: max(StreamSettingsStore.shared.frameRate, 60),
                isHDR: model.cinemaIsHDR,
                isActive: isStreamReady,
                showsNativeControls: showsNativeControls,
                onCollapseFromExpanded: onReturnToWindow
            )
            .opacity(isStreamReady ? 1 : 0)
            .allowsHitTesting(isStreamReady)
            .ignoresSafeArea()

            if !isStreamReady {
                Color.clear
                    .glassBackgroundEffect()
                    .ignoresSafeArea()

                VStack(spacing: 14) {
                    if !isEnded {
                        ProgressView()
                    }
                    Text(model.statusText)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                    if isEnded {
                        Button {
                            Task { await model.restart() }
                        } label: {
                            Label("Reconnect", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isRestarting)
                    }
                }
                .padding(24)
                .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
        }
        .ornament(attachmentAnchor: .scene(.bottom)) {
            HStack(spacing: 12) {
                Label("Cinema Mode", systemImage: "film")
                    .labelStyle(.titleAndIcon)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)

                if let onReturnToWindow {
                    Button(action: onReturnToWindow) {
                        Label("Return to Window", systemImage: "rectangle.compress.vertical")
                    }
                    .help("Return to the normal stream window without reconnecting.")
                }

                Toggle(isOn: $showsNativeControls) {
                    Label("Player Controls", systemImage: "slider.horizontal.below.rectangle")
                }
                .toggleStyle(.button)
                .help("Show or hide native player controls.")

                Button {
                    Task { await model.restart() }
                } label: {
                    Label("Reconnect", systemImage: "arrow.clockwise")
                }
                .disabled(model.isRestarting)
                .help("Reconnect to the host.")

                Button(action: onOpenSettings) {
                    Label("Settings", systemImage: "slider.horizontal.3")
                }
                .help("Open the stream settings window.")

                Button(role: .destructive, action: onExit) {
                    Label("Disconnect", systemImage: "xmark.circle")
                }
                .help("Disconnect. The game keeps running on the host.")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .glassBackgroundEffect(in: Capsule())
            .controlBarGazeVisibility(
                isActiveStream: isStreamReady,
                isInteracting: showRestartPrompt,
                interactionTrigger: interactionNonce
            )
            .simultaneousGesture(
                TapGesture().onEnded {
                    interactionNonce += 1
                }
            )
        }
        .alert(
            "Some settings require restarting the stream to take effect.",
            isPresented: $showRestartPrompt
        ) {
            Button("Restart") {
                dismissWindow(id: "stream-settings-window")
                Task { await model.restart(forceLaunch: true) }
            }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("Restarting keeps this window open and reconnects to the host.")
        }
        .onChange(of: presentation.restartRecommended) { _, requested in
            guard requested else { return }
            presentation.clearRestartRequest()
            guard model.isStreaming else { return }
            showRestartPrompt = true
        }
        .task {
            await model.startWhenReady()
        }
    }
}

// MARK: - AVPlayer Custom Info Tabs (Stream Controls + 3D + HDR)

private struct CinemaPlayerControlsTabView: View {
    let model: StreamSessionModel
    let onReturnToWindow: () -> Void
    let onDisconnect: () -> Void

    @Bindable private var settings = StreamSettingsStore.shared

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
        MVSetStreamSpatialAudio(settings.spatialAudio)
    }

    private var volumeSymbol: String {
        switch model.volume {
        case 0: return "speaker.slash.fill"
        case ..<0.34: return "speaker.wave.1.fill"
        case ..<0.67: return "speaker.wave.2.fill"
        default: return "speaker.wave.3.fill"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Button {
                    model.toggleMute()
                } label: {
                    Image(systemName: volumeSymbol)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)

                Slider(
                    value: Binding(
                        get: { model.volume },
                        set: { model.volume = $0 }
                    ),
                    in: 0...1
                )

                Text("\(Int((model.volume * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 40, alignment: .trailing)
            }

            HStack(spacing: 10) {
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
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)

                Toggle(isOn: $settings.showStats) {
                    Label("Stats", systemImage: "chart.bar.xaxis")
                }
                .toggleStyle(.button)
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)

                Spacer(minLength: 8)

                Button(action: onReturnToWindow) {
                    Label("Return to Window", systemImage: "rectangle.compress.vertical")
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)

                Button(role: .destructive, action: onDisconnect) {
                    Label("Disconnect", systemImage: "xmark.circle")
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
            }

            if settings.showStats, !model.statsText.isEmpty {
                Text(model.statsText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .labelStyle(.titleAndIcon)
        .padding(20)
    }
}

private struct CinemaPlayerHDRTabView: View {
    let model: StreamSessionModel
    let bridge: CinemaPixelBufferBridge

    @Bindable private var settings = StreamSettingsStore.shared

    private var isHDR: Bool { model.cinemaIsHDR }

    private var brightnessBinding: Binding<Double> {
        Binding(
            get: { isHDR ? settings.cinemaHDRBrightness : settings.cinemaSDRBrightness },
            set: {
                if isHDR { settings.cinemaHDRBrightness = $0 } else { settings.cinemaSDRBrightness = $0 }
                model.syncCinemaPictureParams(isHDR: isHDR)
            }
        )
    }

    private var contrastBinding: Binding<Double> {
        Binding(
            get: { isHDR ? settings.cinemaHDRContrast : settings.cinemaSDRContrast },
            set: {
                if isHDR { settings.cinemaHDRContrast = $0 } else { settings.cinemaSDRContrast = $0 }
                model.syncCinemaPictureParams(isHDR: isHDR)
            }
        )
    }

    private var saturationBinding: Binding<Double> {
        Binding(
            get: { isHDR ? settings.cinemaHDRSaturation : settings.cinemaSDRSaturation },
            set: {
                if isHDR { settings.cinemaHDRSaturation = $0 } else { settings.cinemaSDRSaturation = $0 }
                model.syncCinemaPictureParams(isHDR: isHDR)
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(isHDR ? "HDR" : "SDR")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.thinMaterial, in: Capsule())
                Text(isHDR ? "HDR Picture" : "SDR Picture")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            pictureRow(
                "Brightness",
                value: brightnessBinding,
                range: 0.5...2.5,
                step: 0.01,
                valueText: String(format: "%.2f×", brightnessBinding.wrappedValue),
                reset: { brightnessBinding.wrappedValue = 1.0 }
            )
            pictureRow(
                "Contrast",
                value: contrastBinding,
                range: 0.5...2.0,
                step: 0.01,
                valueText: String(format: "%.2f×", contrastBinding.wrappedValue),
                reset: { contrastBinding.wrappedValue = 1.0 }
            )
            pictureRow(
                "Saturation",
                value: saturationBinding,
                range: 0.5...2.0,
                step: 0.01,
                valueText: String(format: "%.2f×", saturationBinding.wrappedValue),
                reset: { saturationBinding.wrappedValue = 1.0 }
            )
        }
        .padding(20)
        .onAppear { model.syncCinemaPictureParams(isHDR: isHDR) }
    }

    @ViewBuilder
    private func pictureRow(
        _ title: LocalizedStringKey,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        valueText: String,
        reset: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.caption.weight(.medium))
                .frame(width: 145, alignment: .leading)
            Slider(value: value, in: range, step: step)
            Text(valueText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 56, alignment: .trailing)
            Button(action: reset) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .buttonBorderShape(.circle)
        }
    }
}

// MARK: - AVPlayerViewController Representable

struct CinemaCompositorPlayerRepresentable: UIViewControllerRepresentable {
    let bridge: CinemaPixelBufferBridge
    let width: Int
    let height: Int
    let fps: Int
    let isHDR: Bool
    var is3D: Bool = false
    var isPackedSBS: Bool = false
    var isSBSOnly: Bool = false
    let isActive: Bool
    let showsNativeControls: Bool
    var model: StreamSessionModel? = nil
    var onDisconnect: (() -> Void)? = nil
    let onCollapseFromExpanded: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.showsPlaybackControls = showsNativeControls
        controller.requiresLinearPlayback = true
        controller.updatesNowPlayingInfoCenter = false
        controller.allowsPictureInPicturePlayback = false
        controller.videoGravity = .resizeAspect
        controller.experienceController.allowedExperiences = .recommended(including: [.expanded])
        controller.experienceController.delegate = context.coordinator
        context.coordinator.onCollapseFromExpanded = onCollapseFromExpanded
        context.coordinator.configureLocked2xSpeed(on: controller)
        context.coordinator.configureCustomPanels(
            on: controller,
            model: model,
            bridge: bridge,
            isHDR: isHDR,
            onReturnToWindow: onCollapseFromExpanded,
            onDisconnect: onDisconnect
        )
        context.coordinator.bind(
            controller: controller,
            bridge: bridge,
            width: width,
            height: height,
            fps: fps,
            isHDR: isHDR,
            is3D: is3D,
            isPackedSBS: isPackedSBS,
            isSBSOnly: isSBSOnly,
            isActive: isActive
        )
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        context.coordinator.onCollapseFromExpanded = onCollapseFromExpanded
        if uiViewController.showsPlaybackControls != showsNativeControls {
            uiViewController.showsPlaybackControls = showsNativeControls
        }
        context.coordinator.bind(
            controller: uiViewController,
            bridge: bridge,
            width: width,
            height: height,
            fps: fps,
            isHDR: isHDR,
            is3D: is3D,
            isPackedSBS: isPackedSBS,
            isSBSOnly: isSBSOnly,
            isActive: isActive
        )
    }

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: Coordinator) {
        uiViewController.experienceController.delegate = nil
        uiViewController.customInfoViewControllers = []
        uiViewController.infoViewActions = []
        coordinator.teardown(controller: uiViewController)
    }

    @MainActor
    final class Coordinator: AVExperienceController.Delegate {
        private struct ConfigKey: Equatable {
            let width: Int
            let height: Int
            let fps: Int
            let isHDR: Bool
            let is3D: Bool
            let isPackedSBS: Bool
            let isSBSOnly: Bool
        }

        var onCollapseFromExpanded: (() -> Void)?
        private weak var boundController: AVPlayerViewController?
        private weak var boundBridge: CinemaPixelBufferBridge?
        private var desiredConfig: ConfigKey?
        private var activeConfig: ConfigKey?
        private var queuePlayer: AVQueuePlayer?
        private var looper: AVPlayerLooper?
        private var setupTask: Task<Void, Never>?
        private var expandTask: Task<Void, Never>?
        private var timeControlObserver: NSKeyValueObservation?
        private var rateObserver: NSKeyValueObservation?
        private var didStartPlaying = false
        private var didAutoExpand = false
        private var isCollapsing = false

        func experienceController(
            _ controller: AVExperienceController,
            didChangeTransitionContext context: AVExperienceController.TransitionContext
        ) {
            if context.fromExperience == .expanded,
               context.toExperience == .embedded,
               context.status == .finished(result: .completed) {
                NSLog("[CinemaCompositor] Collapsed from .expanded -> returning to normal stream window")
                isCollapsing = true
                if let playerVC = boundController {
                    teardown(controller: playerVC)
                }
                onCollapseFromExpanded?()
            }
        }

        func experienceController(
            _ controller: AVExperienceController,
            prepareForTransitionUsing context: AVExperienceController.TransitionContext
        ) async {}

        func experienceController(
            _ controller: AVExperienceController,
            didChangeAvailableExperiences availableExperiences: AVExperienceController.Experiences
        ) {}

        func configureLocked2xSpeed(on controller: AVPlayerViewController) {
            // Empty speeds hides the speed picker UI completely while
            // player.defaultRate = 2.0 keeps playback locked at 2x.
            controller.speeds = []
        }

        func configureCustomPanels(
            on controller: AVPlayerViewController,
            model: StreamSessionModel?,
            bridge: CinemaPixelBufferBridge,
            isHDR: Bool,
            onReturnToWindow: (() -> Void)?,
            onDisconnect: (() -> Void)?
        ) {
            var tabs: [UIViewController] = []

            if let model {
                let controlsVC = UIHostingController(
                    rootView: CinemaPlayerControlsTabView(
                        model: model,
                        onReturnToWindow: { [weak self, weak controller] in
                            guard let self, let controller else { return }
                            self.isCollapsing = true
                            self.teardown(controller: controller)
                            Task { @MainActor in
                                if controller.experienceController.experience == .expanded {
                                    _ = await controller.experienceController.transition(to: .embedded)
                                }
                                onReturnToWindow?()
                            }
                        },
                        onDisconnect: { [weak self, weak controller] in
                            if let self, let controller {
                                self.isCollapsing = true
                                self.teardown(controller: controller)
                            }
                            onDisconnect?()
                        }
                    )
                )
                controlsVC.title = String(localized: "Stream Controls")
                controlsVC.preferredContentSize = CGSize(width: 620, height: 190)
                tabs.append(controlsVC)

                let stereoVC = UIHostingController(
                    rootView: Stereo3DSettingsView(showDebugDepthControls: false)
                )
                stereoVC.title = "3D"
                stereoVC.preferredContentSize = CGSize(width: 580, height: 340)
                tabs.append(stereoVC)

                let hdrVC = UIHostingController(
                    rootView: CinemaPlayerHDRTabView(model: model, bridge: bridge)
                )
                hdrVC.title = String(localized: "Picture")
                hdrVC.preferredContentSize = CGSize(width: 560, height: 215)
                tabs.append(hdrVC)
            }

            controller.customInfoViewControllers = tabs

            var actions: [UIAction] = []
            if let onReturnToWindow {
                actions.append(
                    UIAction(
                        title: String(localized: "Return to Window"),
                        image: UIImage(systemName: "rectangle.compress.vertical")
                    ) { [weak self, weak controller] _ in
                        guard let self, let controller else { return }
                        self.isCollapsing = true
                        self.teardown(controller: controller)
                        Task { @MainActor in
                            if controller.experienceController.experience == .expanded {
                                _ = await controller.experienceController.transition(to: .embedded)
                            }
                            onReturnToWindow()
                        }
                    }
                )
            }
            if let onDisconnect {
                actions.append(
                    UIAction(
                        title: String(localized: "Disconnect"),
                        image: UIImage(systemName: "xmark.circle"),
                        attributes: .destructive
                    ) { [weak self, weak controller] _ in
                        if let self, let controller {
                            self.isCollapsing = true
                            self.teardown(controller: controller)
                        }
                        onDisconnect()
                    }
                )
            }
            controller.infoViewActions = actions
        }

        func bind(
            controller: AVPlayerViewController,
            bridge: CinemaPixelBufferBridge,
            width: Int,
            height: Int,
            fps: Int,
            isHDR: Bool,
            is3D: Bool,
            isPackedSBS: Bool,
            isSBSOnly: Bool,
            isActive: Bool
        ) {
            boundController = controller
            boundBridge = bridge
            guard isActive else {
                isCollapsing = false
                desiredConfig = nil
                teardown(controller: controller)
                return
            }
            guard !isCollapsing else { return }

            let desired = ConfigKey(
                width: width,
                height: height,
                fps: fps,
                isHDR: isHDR,
                is3D: is3D,
                isPackedSBS: isPackedSBS,
                isSBSOnly: isSBSOnly
            )
            desiredConfig = desired

            // visionOS AVPlayerViewController stalls if its very first embedded
            // AVPlayerItem uses stereoscopic outputBufferDescription before
            // expanding. Start in 2D first, then promote to stereo right after
            // auto-expanding to `.expanded`.
            let effectiveIs3D = didAutoExpand ? is3D : false
            let config = ConfigKey(
                width: width,
                height: height,
                fps: fps,
                isHDR: isHDR,
                is3D: effectiveIs3D,
                isPackedSBS: isPackedSBS,
                isSBSOnly: isSBSOnly
            )
            if activeConfig == config, let player = queuePlayer {
                if player.timeControlStatus != .playing {
                    player.playImmediately(atRate: controller.selectedSpeed?.rate ?? 2.0)
                }
                return
            }

            activeConfig = config
            didStartPlaying = false
            setupTask?.cancel()
            setupTask = Task { @MainActor [weak self, weak controller] in
                guard let url = await DummyCinemaCarrierGenerator.ensureCarrierURL() else {
                    NSLog("[CinemaCompositor] Failed to generate carrier asset")
                    return
                }
                let asset = AVURLAsset(url: url)
                let duration = (try? await asset.load(.duration)) ?? CMTime(value: 86_400, timescale: 1)
                guard let self, let controller, !Task.isCancelled, self.activeConfig == config else { return }
                self.startPlayback(
                    controller: controller,
                    asset: asset,
                    duration: duration,
                    bridge: bridge,
                    config: config
                )
            }
        }

        private func startPlayback(
            controller: AVPlayerViewController,
            asset: AVURLAsset,
            duration: CMTime,
            bridge: CinemaPixelBufferBridge,
            config: ConfigKey
        ) {
            stopPlayerOnly(controller: controller)

            let targetFPS = Int32(max(30, min(config.fps, 120)))
            bridge.configureTargetFPS(Int(targetFPS), isStereo: config.is3D, isHDR: config.isHDR)

            let instruction = CinemaVideoCompositionInstruction(
                timeRange: CMTimeRange(start: .zero, duration: duration),
                bridge: bridge
            )

            let colorPrimaries = config.isHDR ? AVVideoColorPrimaries_ITU_R_2020 : AVVideoColorPrimaries_ITU_R_709_2
            let colorTransfer = config.isHDR ? AVVideoTransferFunction_SMPTE_ST_2084_PQ : AVVideoTransferFunction_IEC_sRGB
            let colorMatrix = config.isHDR ? AVVideoYCbCrMatrix_ITU_R_2020 : AVVideoYCbCrMatrix_ITU_R_709_2
            let isSplitSBS = config.is3D && (config.isPackedSBS || config.isSBSOnly)
            let isFullSBS = Double(config.width) / Double(max(config.height, 1)) > 2.6
            let renderWidth = isSplitSBS ? max(config.width / 2, 640) : config.width
            let renderHeight = (isSplitSBS && !isFullSBS) ? max(config.height / 2, 360) : config.height
            let renderSize = CGSize(width: renderWidth, height: renderHeight)

            let outputBufferDescription: [[CMTag]]? = config.is3D
                ? [
                    [.stereoView(.leftEye), .projectionType(.rectangular), .videoLayerID(0)],
                    [.stereoView(.rightEye), .projectionType(.rectangular), .videoLayerID(1)],
                ]
                : nil

            let compositionConfig = AVVideoComposition.Configuration(
                colorPrimaries: colorPrimaries,
                colorTransferFunction: colorTransfer,
                colorYCbCrMatrix: colorMatrix,
                customVideoCompositorClass: CinemaFrameInjectorCompositor.self,
                frameDuration: CMTime(value: 1, timescale: targetFPS),
                instructions: [instruction],
                outputBufferDescription: outputBufferDescription,
                renderSize: renderSize
            )
            let composition = AVVideoComposition(configuration: compositionConfig)

            let templateItem = AVPlayerItem(asset: asset)
            templateItem.videoComposition = composition

            let player = AVQueuePlayer()
            player.isMuted = true
            player.automaticallyWaitsToMinimizeStalling = false
            player.defaultRate = 2.0
            let looper = AVPlayerLooper(player: player, templateItem: templateItem)

            timeControlObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self, weak player, weak controller] observed, _ in
                Task { @MainActor in
                    guard let self, let player, player === observed, !self.isCollapsing else { return }
                    if player.timeControlStatus == .playing {
                        self.didStartPlaying = true
                        if let controller {
                            self.autoExpandIfNeeded(controller: controller)
                        }
                    } else if player.timeControlStatus == .paused {
                        // Live stream should never stay paused if the user taps pause.
                        player.defaultRate = 2.0
                        player.playImmediately(atRate: 2.0)
                    }
                }
            }

            rateObserver = player.observe(\.rate, options: [.new]) { [weak self, weak player] observed, _ in
                Task { @MainActor in
                    guard let self, let player, player === observed, !self.isCollapsing else { return }
                    if player.rate != 2.0 {
                        player.defaultRate = 2.0
                        player.playImmediately(atRate: 2.0)
                    }
                }
            }

            self.queuePlayer = player
            self.looper = looper
            controller.player = player
            configureLocked2xSpeed(on: controller)
            player.playImmediately(atRate: 2.0)
            autoExpandIfNeeded(controller: controller)
            NSLog(
                "[CinemaCompositor] Started AVVideoCompositing %dx%d@%dfps speed=2.0x hdr=%d",
                config.width,
                config.height,
                targetFPS,
                config.isHDR ? 1 : 0
            )
        }

        private func autoExpandIfNeeded(controller: AVPlayerViewController) {
            guard !didAutoExpand, !isCollapsing else { return }
            expandTask?.cancel()
            expandTask = Task { @MainActor [weak self, weak controller] in
                // Give the hosting window a brief tick to settle before expanding
                // so AVExperienceController transitions cleanly on first open.
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, !Task.isCancelled, !self.isCollapsing, let controller else { return }
                if controller.experienceController.experience != .expanded {
                    let result = await controller.experienceController.transition(to: .expanded)
                    NSLog("[CinemaCompositor] auto transition(to: .expanded) -> %@", String(describing: result))
                    if controller.experienceController.experience == .expanded {
                        self.didAutoExpand = true
                    }
                } else {
                    self.didAutoExpand = true
                }
                if self.didAutoExpand,
                   let desired = self.desiredConfig,
                   desired.is3D,
                   self.activeConfig?.is3D != true,
                   let bridge = self.boundBridge {
                    self.bind(
                        controller: controller,
                        bridge: bridge,
                        width: desired.width,
                        height: desired.height,
                        fps: desired.fps,
                        isHDR: desired.isHDR,
                        is3D: desired.is3D,
                        isPackedSBS: desired.isPackedSBS,
                        isSBSOnly: desired.isSBSOnly,
                        isActive: true
                    )
                }
            }
        }

        private func stopPlayerOnly(controller: AVPlayerViewController) {
            timeControlObserver?.invalidate()
            timeControlObserver = nil
            rateObserver?.invalidate()
            rateObserver = nil
            expandTask?.cancel()
            expandTask = nil
            looper?.disableLooping()
            looper = nil
            queuePlayer?.pause()
            queuePlayer?.removeAllItems()
            queuePlayer = nil
            controller.player = nil
        }

        func teardown(controller: AVPlayerViewController) {
            setupTask?.cancel()
            setupTask = nil
            activeConfig = nil
            didStartPlaying = false
            didAutoExpand = false
            stopPlayerOnly(controller: controller)
        }
    }
}

//
//  StreamSettingsStore.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

import AVFoundation
import Foundation
import Observation

struct StreamResolution: Hashable, Identifiable {
    var width: Int32
    var height: Int32

    var id: String { "\(width)x\(height)" }

    var title: String { "\(width) × \(height)" }

    var aspectRatio: Double {
        Double(width) / Double(max(height, 1))
    }

    var aspectDescription: String {
        let divisor = Self.gcd(Int(width), Int(height))
        guard divisor > 0 else { return "\(width):\(height)" }
        return "\(Int(width) / divisor):\(Int(height) / divisor)"
    }

    static let p720 = StreamResolution(width: 1280, height: 720)
    static let p1080 = StreamResolution(width: 1920, height: 1080)
    static let p1440 = StreamResolution(width: 2560, height: 1440)
    static let p4k = StreamResolution(width: 3840, height: 2160)

    static let presets: [StreamResolution] = [
        .p720, .p1080, .p1440, .p4k,
        StreamResolution(width: 5120, height: 2880),
        StreamResolution(width: 1920, height: 1200),
        StreamResolution(width: 2560, height: 1600),
        StreamResolution(width: 3440, height: 1440),
        // 32:9 is the side-by-side 3D frame shape (two 16:9 eyes).
        StreamResolution(width: 3840, height: 1080),
        StreamResolution(width: 3840, height: 1600),
        StreamResolution(width: 5120, height: 1440)
    ]

    static func legacy(_ rawValue: String) -> StreamResolution? {
        switch rawValue {
        case "p720": return .p720
        case "p1080": return .p1080
        case "p1440": return .p1440
        case "p4k": return .p4k
        default: return nil
        }
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int {
        var a = abs(a)
        var b = abs(b)
        while b != 0 {
            let remainder = a % b
            a = b
            b = remainder
        }
        return a
    }
}

enum CodecPreference: String, CaseIterable, Identifiable {
    case auto
    case h264
    case hevc
    case av1

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return String(localized: "Auto")
        case .h264: return "H.264"
        case .hevc: return "HEVC"
        case .av1: return "AV1"
        }
    }

    /// HDR10 requires a 10-bit codec. H.264 has no 10-bit profile.
    var supportsHDR: Bool {
        self != .h264
    }
}

enum AudioMode: String, CaseIterable, Identifiable {
    case auto
    case stereo
    case surround51
    case surround71

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return String(localized: "Auto")
        case .stereo: return String(localized: "Stereo")
        case .surround51: return String(localized: "5.1 Surround")
        case .surround71: return String(localized: "7.1 Surround")
        }
    }
}

enum ControlBarPosition: String, CaseIterable, Identifiable {
    case top
    case bottom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .top: return String(localized: "Top")
        case .bottom: return String(localized: "Bottom")
        }
    }
}

@MainActor
@Observable
final class StreamSettingsStore {
    static let shared = StreamSettingsStore()

    private static let legacyStorageKey = "mv.streamSettings.v1"
    private static let migratedKey = "mv.settingsMigratedToCoreData"
    private static let audioModeKey = "mv.audioMode"
    private static let spatialAudioKey = "mv.spatialAudio"
    private static let spatialAudioFollowsScreenKey = "mv.spatialAudioFollowsScreen"
    private static let mouseInputModeKey = "mv.mouseInputMode"
    private static let legacyTouchpadModeKey = "mv.touchpadMode"
    private static let hideChromeDuringMouseKey = "mv.hideChromeDuringMouseInput"
    private static let suppressRestoreTapKey = "mv.suppressRestoreTap"
    private static let invertScrollKey = "mv.invertScroll"
    private static let mousePointerSpeedKey = "mv.mousePointerSpeed"
    private static let mouseScrollSpeedKey = "mv.mouseScrollSpeed"
    private static let showLocalCursorKey = "mv.showLocalCursor"
    private static let hdrSdrBrightnessKey = "mv.hdrSdrBrightness"
    private static let hdrHighlightHeadroomKey = "mv.hdrHighlightHeadroom"
    private static let hdrSdrWhiteNitsKey = "mv.hdrSdrWhiteNits"
    private static let hdrWhiteDefault239_8MigrationKey = "mv.hdrWhiteResetTo239_8"
    private static let hdrHeadroomKneeV2MigrationKey = "mv.hdrHeadroomKneeV2Migration"
    private static let hdrHeadroomScaleV3MigrationKey = "mv.hdrHeadroomScaleV3Migration"
    private static let hdrSaturationKey = "mv.hdrSaturation"
    private static let cinemaHDRBrightnessKey = "mv.cinemaHDRBrightness"
    private static let cinemaHDRContrastKey = "mv.cinemaHDRContrast"
    private static let cinemaHDRSaturationKey = "mv.cinemaHDRSaturation"
    private static let cinemaSDRBrightnessKey = "mv.cinemaSDRBrightness"
    private static let cinemaSDRContrastKey = "mv.cinemaSDRContrast"
    private static let cinemaSDRSaturationKey = "mv.cinemaSDRSaturation"
    private static let dimSurroundingsKey = "mv.dimSurroundings"
    private static let autoHideControlsKey = "mv.autoHideControls"
    private static let autoHideControlsDelayKey = "mv.autoHideControlsDelay"
    private static let controlBarPositionKey = "mv.controlBarPosition"
    private static let stereoSBSKey = "mv.stereoSBS"
    private static let packedSBSInputKey = "mv.packedSBSInput"
    private static let sbsOnlyKey = "mv.sbsOnly"
    private static let windowCornerRadiusKey = "mv.windowCornerRadius"
    private static let antiShimmerKey = "mv.antiShimmerMipmaps"
    private static let screenCurvatureKey = "mv.screenCurvature"
    private static let immersiveScreenWidthKey = "mv.immersiveScreenWidth"
    private static let immersiveScreenPosXKey = "mv.immersiveScreenPosX"
    private static let immersiveScreenPosYKey = "mv.immersiveScreenPosY"
    private static let immersiveScreenPosZKey = "mv.immersiveScreenPosZ"

    private let dataManager = DataManager()
    private var isLoading = false
    /// Defaults for the HDR trims. The settings sliders reset to these, so a
    /// single definition keeps the reset buttons and the load path in step.
    enum HDRDefault {
        /// SDR content inside an HDR stream, relative to reference white.
        static let sdrBrightness = 1.0
        /// HDR headroom setting (1.1...4.0; 2.0 = 1:1 native HDR highlights).
        static let highlightHeadroom = 2.0
        /// Host SDR white point in nits.
        static let sdrWhiteNits = 239.8
        /// Saturation calibration for the HDR presentation path.
        static let saturation = 1.0
    }

    enum WindowDefault {
        static let cornerRadius = 1.2
        static let screenCurvature = 0.0
        static let autoHideControlsDelay = 5.0
        static let immersiveScreenWidth = 3.4
        static let immersiveScreenPosX = 0.0
        static let immersiveScreenPosY = 1.45
        static let immersiveScreenPosZ = -2.4
    }

    static func screenCurvatureDescription(for percent: Double) -> String {
        guard percent > 0 else { return String(localized: "Flat") }
        let radiusMeters = StreamVideoPlaneMesh.curvatureRadius(for: Float(percent / 100.0))
        let radiusMM = Int((radiusMeters * 1000).rounded())
        return String(format: "%dR (%.0f%%)", radiusMM, percent)
    }


    var resolution: StreamResolution = .p1080 {
        didSet { save() }
    }
    var frameRate: Int = 60 {
        didSet { save() }
    }
    var bitrateMbps: Int = 10 {
        didSet { save() }
    }
    var codec: CodecPreference = .auto {
        didSet { save() }
    }
    var hdrEnabled: Bool = false {
        didSet { save() }
    }
    var audioMode: AudioMode = .auto {
        didSet { save() }
    }
    var mouseMode: MouseTrackingMode = .relative {
        didSet { save() }
    }
    var mouseInputMode: MouseInputMode = .touchscreenGCMouse {
        didSet {
            UserDefaults.standard.set(mouseInputMode.rawValue, forKey: Self.mouseInputModeKey)
        }
    }
    /// While a physical mouse is connected during a stream, hide the control
    /// ornament, the system cursor, and window resizing so the pointer cannot
    /// wander onto visionOS window chrome.
    var hideChromeDuringMouseInput: Bool = true {
        didSet {
            UserDefaults.standard.set(hideChromeDuringMouseInput, forKey: Self.hideChromeDuringMouseKey)
        }
    }
    /// When the controls are hidden (by mouse capture or auto-hide), make the
    /// first gaze tap only release capture / restore controls instead of also
    /// sending a touch to the host.
    var suppressRestoreTap: Bool = true {
        didSet {
            UserDefaults.standard.set(suppressRestoreTap, forKey: Self.suppressRestoreTapKey)
        }
    }
    /// Flip the vertical wheel direction for mouse/trackpad scrolling.
    var invertScroll: Bool = false {
        didSet {
            UserDefaults.standard.set(invertScroll, forKey: Self.invertScrollKey)
        }
    }
    /// Multiplier for physical-mouse relative movement. 1.0 forwards the
    /// deltas unchanged.
    var mousePointerSpeed: Double = 1.0 {
        didSet {
            UserDefaults.standard.set(mousePointerSpeed, forKey: Self.mousePointerSpeedKey)
        }
    }
    /// Multiplier for mouse, trackpad, and touchpad scroll sensitivity.
    var scrollSpeed: Double = 1.0 {
        didSet {
            UserDefaults.standard.set(scrollSpeed, forKey: Self.mouseScrollSpeedKey)
        }
    }
    /// Draw a local cursor over the picture while the mouse is captured.
    /// Off by default: the host normally draws its own cursor in the video.
    var showLocalCursor: Bool = false {
        didSet {
            UserDefaults.standard.set(showLocalCursor, forKey: Self.showLocalCursorKey)
        }
    }
    /// HDR-mode SDR white level. Lower values dim SDR content in an HDR
    /// stream without touching highlights above the reference white.
    var hdrSdrBrightness: Double = HDRDefault.sdrBrightness {
        didSet {
            UserDefaults.standard.set(hdrSdrBrightness, forKey: Self.hdrSdrBrightnessKey)
        }
    }
    /// Tone-map peak for HDR highlights, in EDR units (1.0 = SDR white).
    var hdrHighlightHeadroom: Double = HDRDefault.highlightHeadroom {
        didSet {
            UserDefaults.standard.set(hdrHighlightHeadroom, forKey: Self.hdrHighlightHeadroomKey)
        }
    }
    /// Host SDR white point in nits. PQ content is normalised by this so the
    /// host's desktop white maps to EDR 1.0 instead of 1.48x/2.36x.
    var hdrSdrWhiteNits: Double = HDRDefault.sdrWhiteNits {
        didSet {
            UserDefaults.standard.set(hdrSdrWhiteNits, forKey: Self.hdrSdrWhiteNitsKey)
        }
    }
    /// Fine saturation calibration for the HDR presentation path.
    var hdrSaturation: Double = HDRDefault.saturation {
        didSet {
            UserDefaults.standard.set(hdrSaturation, forKey: Self.hdrSaturationKey)
        }
    }
    /// Persisted picture trims for the system AVPlayer (separate for HDR and SDR).
    var cinemaHDRBrightness: Double = 1.0 {
        didSet { UserDefaults.standard.set(cinemaHDRBrightness, forKey: Self.cinemaHDRBrightnessKey) }
    }
    var cinemaHDRContrast: Double = 1.0 {
        didSet { UserDefaults.standard.set(cinemaHDRContrast, forKey: Self.cinemaHDRContrastKey) }
    }
    var cinemaHDRSaturation: Double = 1.0 {
        didSet { UserDefaults.standard.set(cinemaHDRSaturation, forKey: Self.cinemaHDRSaturationKey) }
    }
    var cinemaSDRBrightness: Double = 1.0 {
        didSet { UserDefaults.standard.set(cinemaSDRBrightness, forKey: Self.cinemaSDRBrightnessKey) }
    }
    var cinemaSDRContrast: Double = 1.0 {
        didSet { UserDefaults.standard.set(cinemaSDRContrast, forKey: Self.cinemaSDRContrastKey) }
    }
    var cinemaSDRSaturation: Double = 1.0 {
        didSet { UserDefaults.standard.set(cinemaSDRSaturation, forKey: Self.cinemaSDRSaturationKey) }
    }
    /// Dim surrounding passthrough environment around the stream window.
    var dimSurroundings: Bool = false {
        didSet {
            UserDefaults.standard.set(dimSurroundings, forKey: Self.dimSurroundingsKey)
        }
    }
    /// Automatically hide the stream control bar after inactivity; tap the
    /// screen to reveal it again.
    var autoHideControls: Bool = false {
        didSet {
            UserDefaults.standard.set(autoHideControls, forKey: Self.autoHideControlsKey)
        }
    }
    /// Delay in seconds before the stream control bar auto-hides.
    var autoHideControlsDelay: Double = WindowDefault.autoHideControlsDelay {
        didSet {
            UserDefaults.standard.set(autoHideControlsDelay, forKey: Self.autoHideControlsDelayKey)
        }
    }
    /// Placement of the stream control bar (top or bottom of the screen).
    var controlBarPosition: ControlBarPosition = .top {
        didSet {
            UserDefaults.standard.set(controlBarPosition.rawValue, forKey: Self.controlBarPositionKey)
        }
    }
    var showStats: Bool = true {
        didSet { save() }
    }
    var framePacing: Bool = true {
        didSet { save() }
    }
    var optimizeGameSettings: Bool = true {
        didSet { save() }
    }
    var playAudioOnPC: Bool = false {
        didSet { save() }
    }
    var swapABXY: Bool = false {
        didSet { save() }
    }
    var multiController: Bool = false {
        didSet { save() }
    }
    var spatialAudio: Bool = false {
        didSet { save() }
    }
    /// When Spatial Audio is enabled in Immersive Mode, `true` anchors the
    /// soundstage to the curved 3D screen entity (RealityKit SpatialAudioComponent),
    /// while `false` uses AVAudioSession's fixed head-tracked soundstage.
    var spatialAudioFollowsScreen: Bool = true {
        didSet { save() }
    }
    /// Present the stream through the window's side-by-side stereo plane.
    /// Mono streams are converted to stereo by the real-time 2D→3D pipeline
    /// (depth model + Metal synthesis); a packed SBS stream is split one half
    /// per eye. The tuning lives in `Realtime3DSettingsStore`.
    var stereoSBS: Bool = false {
        didSet {
            UserDefaults.standard.set(stereoSBS, forKey: Self.stereoSBSKey)
        }
    }
    /// Assert that a very wide (3:1 or wider) stream is already packed
    /// side-by-side instead of a mono frame to convert. Off by default: a
    /// 32:9 frame is still detected automatically; enable this for other
    /// packed sources.
    var packedSBSInput: Bool = false {
        didSet {
            UserDefaults.standard.set(packedSBSInput, forKey: Self.packedSBSInputKey)
        }
    }
    /// "SBS Only": show the stream's halves as they arrive instead of running
    /// the on-device 2D→3D model. Unlike `packedSBSInput` this does not change
    /// how the frame is sized; it only picks the display path.
    var sbsOnly: Bool = false {
        didSet {
            UserDefaults.standard.set(sbsOnly, forKey: Self.sbsOnlyKey)
        }
    }
    /// Corner radius of the video plane, as a percentage of its width. 0 gives
    /// the picture square corners; 1.2 matches the window's rounded shape.
    var windowCornerRadius: Double = WindowDefault.cornerRadius {
        didSet {
            UserDefaults.standard.set(windowCornerRadius, forKey: Self.windowCornerRadiusKey)
        }
    }
    /// Allocate and generate a mipmap chain for the video drawable in both 2D
    /// and 3D, so a minified picture is filtered instead of shimmering. Off
    /// samples level 0, which keeps the sharpest, most direct picture.
    var antiShimmerMipmaps: Bool = false {
        didSet {
            UserDefaults.standard.set(antiShimmerMipmaps, forKey: Self.antiShimmerKey)
        }
    }
    /// Curvature of the video plane as a percentage of a 90° wrap. 0 keeps the
    /// picture flat; higher values bend it into a concave cylinder arc.
    var screenCurvature: Double = WindowDefault.screenCurvature {
        didSet {
            UserDefaults.standard.set(screenCurvature, forKey: Self.screenCurvatureKey)
        }
    }
    /// Physical arc width (meters) of the unbounded immersive curved screen.
    var immersiveScreenWidth: Double = WindowDefault.immersiveScreenWidth {
        didSet {
            UserDefaults.standard.set(immersiveScreenWidth, forKey: Self.immersiveScreenWidthKey)
        }
    }
    /// Saved 3D position (meters) of the immersive screen rig.
    var immersiveScreenPosX: Double = WindowDefault.immersiveScreenPosX {
        didSet {
            UserDefaults.standard.set(immersiveScreenPosX, forKey: Self.immersiveScreenPosXKey)
        }
    }
    var immersiveScreenPosY: Double = WindowDefault.immersiveScreenPosY {
        didSet {
            UserDefaults.standard.set(immersiveScreenPosY, forKey: Self.immersiveScreenPosYKey)
        }
    }
    var immersiveScreenPosZ: Double = WindowDefault.immersiveScreenPosZ {
        didSet {
            UserDefaults.standard.set(immersiveScreenPosZ, forKey: Self.immersiveScreenPosZKey)
        }
    }

    /// Only used for the one-time migration away from the old UserDefaults blob.
    private struct LegacyStored: Codable {
        var resolution: String
        var frameRate: Int
        var bitrateMbps: Int
        var codec: String
        var hdrEnabled: Bool
        var audioMode: String
        var mouseMode: String
        var showStats: Bool
        var framePacing: Bool?
        var optimizeGameSettings: Bool?
        var playAudioOnPC: Bool?
        var swapABXY: Bool?
        var multiController: Bool?
        var spatialAudio: Bool?
    }

    private init() {
        // Core Data's Settings.uniqueId is non-optional. HttpManager uses this
        // fixed client id, so seed the settings record with the same value
        // before the first save.
        dataManager.updateUniqueId("0123456789ABCDEF")

        isLoading = true
        if !UserDefaults.standard.bool(forKey: Self.migratedKey) {
            if let legacy = Self.loadLegacy() {
                apply(legacy)
            } else {
                applyDefaults()
            }
            isLoading = false
            UserDefaults.standard.set(true, forKey: Self.migratedKey)
            UserDefaults.standard.removeObject(forKey: Self.legacyStorageKey)
            save()
        } else {
            apply(official: dataManager.getSettings())
            isLoading = false
        }

        if let raw = UserDefaults.standard.string(forKey: Self.mouseInputModeKey),
           let mode = MouseInputMode(rawValue: raw) {
            mouseInputMode = mode
        } else {
            mouseInputMode = UserDefaults.standard.bool(forKey: Self.legacyTouchpadModeKey)
                ? .touchpad
                : .touchscreenGCMouse
        }
        hideChromeDuringMouseInput = UserDefaults.standard.object(forKey: Self.hideChromeDuringMouseKey) as? Bool ?? true
        suppressRestoreTap = UserDefaults.standard.object(forKey: Self.suppressRestoreTapKey) as? Bool ?? true
        invertScroll = UserDefaults.standard.bool(forKey: Self.invertScrollKey)
        if UserDefaults.standard.object(forKey: Self.mousePointerSpeedKey) != nil {
            mousePointerSpeed = UserDefaults.standard.double(forKey: Self.mousePointerSpeedKey)
        }
        if UserDefaults.standard.object(forKey: Self.mouseScrollSpeedKey) != nil {
            scrollSpeed = min(max(UserDefaults.standard.double(forKey: Self.mouseScrollSpeedKey), 0.10), 3.0)
        }
        showLocalCursor = UserDefaults.standard.bool(forKey: Self.showLocalCursorKey)
        if UserDefaults.standard.object(forKey: Self.hdrSdrBrightnessKey) != nil {
            hdrSdrBrightness = UserDefaults.standard.double(forKey: Self.hdrSdrBrightnessKey)
        }
        if UserDefaults.standard.object(forKey: Self.hdrHighlightHeadroomKey) != nil {
            hdrHighlightHeadroom = min(
                max(UserDefaults.standard.double(forKey: Self.hdrHighlightHeadroomKey), 1.1),
                4.0
            )
            // Reset legacy saved values (such as 4.0/8.0 from the previous shoulder curve)
            // cleanly to 2.0 when adopting the 1.1...4.0 scale.
            if !UserDefaults.standard.bool(forKey: Self.hdrHeadroomScaleV3MigrationKey) {
                hdrHighlightHeadroom = HDRDefault.highlightHeadroom
            }
        }
        UserDefaults.standard.set(true, forKey: Self.hdrHeadroomKneeV2MigrationKey)
        UserDefaults.standard.set(true, forKey: Self.hdrHeadroomScaleV3MigrationKey)
        if UserDefaults.standard.object(forKey: Self.hdrSdrWhiteNitsKey) != nil {
            hdrSdrWhiteNits = min(
                max(UserDefaults.standard.double(forKey: Self.hdrSdrWhiteNitsKey), 80.0),
                480.0
            )
            // Reset untouched 203.0 from the BT.2408 default experiment back to 239.8 once.
            if !UserDefaults.standard.bool(forKey: Self.hdrWhiteDefault239_8MigrationKey),
               abs(hdrSdrWhiteNits - 203.0) < 0.05 {
                hdrSdrWhiteNits = HDRDefault.sdrWhiteNits
            }
        }
        UserDefaults.standard.set(true, forKey: Self.hdrWhiteDefault239_8MigrationKey)
        if UserDefaults.standard.object(forKey: Self.hdrSaturationKey) != nil {
            hdrSaturation = min(
                max(UserDefaults.standard.double(forKey: Self.hdrSaturationKey), 0.85),
                1.15
            )
        }
        if UserDefaults.standard.object(forKey: Self.cinemaHDRBrightnessKey) != nil {
            cinemaHDRBrightness = min(max(UserDefaults.standard.double(forKey: Self.cinemaHDRBrightnessKey), 0.5), 2.5)
        }
        if UserDefaults.standard.object(forKey: Self.cinemaHDRContrastKey) != nil {
            cinemaHDRContrast = min(max(UserDefaults.standard.double(forKey: Self.cinemaHDRContrastKey), 0.5), 2.0)
        }
        if UserDefaults.standard.object(forKey: Self.cinemaHDRSaturationKey) != nil {
            cinemaHDRSaturation = min(max(UserDefaults.standard.double(forKey: Self.cinemaHDRSaturationKey), 0.5), 2.0)
        }
        if UserDefaults.standard.object(forKey: Self.cinemaSDRBrightnessKey) != nil {
            cinemaSDRBrightness = min(max(UserDefaults.standard.double(forKey: Self.cinemaSDRBrightnessKey), 0.5), 2.5)
        }
        if UserDefaults.standard.object(forKey: Self.cinemaSDRContrastKey) != nil {
            cinemaSDRContrast = min(max(UserDefaults.standard.double(forKey: Self.cinemaSDRContrastKey), 0.5), 2.0)
        }
        if UserDefaults.standard.object(forKey: Self.cinemaSDRSaturationKey) != nil {
            cinemaSDRSaturation = min(max(UserDefaults.standard.double(forKey: Self.cinemaSDRSaturationKey), 0.5), 2.0)
        }
        dimSurroundings = UserDefaults.standard.bool(forKey: Self.dimSurroundingsKey)
        autoHideControls = UserDefaults.standard.bool(forKey: Self.autoHideControlsKey)
        if UserDefaults.standard.object(forKey: Self.autoHideControlsDelayKey) != nil {
            autoHideControlsDelay = min(
                max(UserDefaults.standard.double(forKey: Self.autoHideControlsDelayKey), 1.0),
                30.0
            )
        }
        stereoSBS = UserDefaults.standard.bool(forKey: Self.stereoSBSKey)
        packedSBSInput = UserDefaults.standard.bool(forKey: Self.packedSBSInputKey)
        sbsOnly = UserDefaults.standard.bool(forKey: Self.sbsOnlyKey)
        if UserDefaults.standard.object(forKey: Self.windowCornerRadiusKey) != nil {
            windowCornerRadius = UserDefaults.standard.double(forKey: Self.windowCornerRadiusKey)
        }
        antiShimmerMipmaps = UserDefaults.standard.bool(forKey: Self.antiShimmerKey)
        screenCurvature = UserDefaults.standard.double(forKey: Self.screenCurvatureKey)
        if let rawPos = UserDefaults.standard.string(forKey: Self.controlBarPositionKey),
           let pos = ControlBarPosition(rawValue: rawPos) {
            controlBarPosition = pos
        } else {
            controlBarPosition = .top
        }
        if UserDefaults.standard.object(forKey: Self.immersiveScreenWidthKey) != nil {
            immersiveScreenWidth = min(
                max(UserDefaults.standard.double(forKey: Self.immersiveScreenWidthKey), 0.5),
                14.0
            )
        }
        if UserDefaults.standard.object(forKey: Self.immersiveScreenPosXKey) != nil {
            immersiveScreenPosX = UserDefaults.standard.double(forKey: Self.immersiveScreenPosXKey)
        }
        if UserDefaults.standard.object(forKey: Self.immersiveScreenPosYKey) != nil {
            immersiveScreenPosY = UserDefaults.standard.double(forKey: Self.immersiveScreenPosYKey)
        }
        if UserDefaults.standard.object(forKey: Self.immersiveScreenPosZKey) != nil {
            immersiveScreenPosZ = UserDefaults.standard.double(forKey: Self.immersiveScreenPosZKey)
        }
    }

    func reset() {
        isLoading = true
        applyDefaults()
        isLoading = false
        save()
        stereoSBS = false
        packedSBSInput = false
        sbsOnly = false
    }

    internal func reloadOfficialSettings() {
        isLoading = true
        defer { isLoading = false }
        apply(official: dataManager.getSettings())
    }

    // MARK: - Loading

    private static func loadLegacy() -> LegacyStored? {
        guard let data = UserDefaults.standard.data(forKey: legacyStorageKey) else { return nil }
        return try? JSONDecoder().decode(LegacyStored.self, from: data)
    }

    private func applyDefaults() {
        resolution = .p1080
        frameRate = 60
        bitrateMbps = 10
        codec = .auto
        hdrEnabled = false
        audioMode = .auto
        mouseMode = .relative
        mouseInputMode = .touchscreenGCMouse
        hideChromeDuringMouseInput = true
        suppressRestoreTap = true
        invertScroll = false
        mousePointerSpeed = 1.0
        scrollSpeed = 1.0
        showLocalCursor = false
        hdrSdrBrightness = HDRDefault.sdrBrightness
        hdrHighlightHeadroom = HDRDefault.highlightHeadroom
        hdrSdrWhiteNits = HDRDefault.sdrWhiteNits
        hdrSaturation = HDRDefault.saturation
        dimSurroundings = false
        autoHideControls = false
        autoHideControlsDelay = WindowDefault.autoHideControlsDelay
        controlBarPosition = .top
        showStats = true
        framePacing = true
        optimizeGameSettings = true
        playAudioOnPC = false
        swapABXY = false
        multiController = false
        spatialAudio = false
        spatialAudioFollowsScreen = true
        stereoSBS = false
        packedSBSInput = false
        sbsOnly = false
        windowCornerRadius = WindowDefault.cornerRadius
        antiShimmerMipmaps = false
        screenCurvature = WindowDefault.screenCurvature
        immersiveScreenWidth = WindowDefault.immersiveScreenWidth
        immersiveScreenPosX = WindowDefault.immersiveScreenPosX
        immersiveScreenPosY = WindowDefault.immersiveScreenPosY
        immersiveScreenPosZ = WindowDefault.immersiveScreenPosZ
    }

    private func apply(_ legacy: LegacyStored) {
        resolution = StreamResolution.legacy(legacy.resolution) ?? .p1080
        frameRate = min(max(legacy.frameRate, 1), 240)
        bitrateMbps = min(max(legacy.bitrateMbps, 1), 1000)
        codec = CodecPreference(rawValue: legacy.codec) ?? .auto
        hdrEnabled = legacy.hdrEnabled
        audioMode = AudioMode(rawValue: legacy.audioMode) ?? .auto
        mouseMode = MouseTrackingMode(rawValue: legacy.mouseMode) ?? .relative
        showStats = legacy.showStats
        framePacing = legacy.framePacing ?? true
        optimizeGameSettings = legacy.optimizeGameSettings ?? true
        playAudioOnPC = legacy.playAudioOnPC ?? false
        swapABXY = legacy.swapABXY ?? false
        multiController = legacy.multiController ?? false
        spatialAudio = legacy.spatialAudio ?? false
    }

    private func apply(official: TemporarySettings?) {
        guard let official else {
            applyDefaults()
            return
        }

        let width = Int(official.width?.intValue ?? 1920)
        let height = Int(official.height?.intValue ?? 1080)
        resolution = StreamResolution(
            width: Int32(min(max(width, 160), 7680)),
            height: Int32(min(max(height, 120), 4320))
        )

        let storedFrameRate = Int(official.framerate?.intValue ?? 60)
        frameRate = min(max(storedFrameRate, 1), 240)
        bitrateMbps = min(max(Int(official.bitrate?.intValue ?? 10000) / 1000, 1), 1000)
        codec = CodecPreference(officialValue: Int(official.preferredCodecValue()))
        hdrEnabled = official.enableHdr
        mouseMode = official.absoluteTouchMode ? .absolute : .relative
        showStats = official.statsOverlay
        framePacing = official.useFramePacing
        optimizeGameSettings = official.optimizeGames
        playAudioOnPC = official.playAudioOnPC
        swapABXY = official.swapABXYButtons
        multiController = official.multiController
        audioMode = AudioMode(rawValue: UserDefaults.standard.string(forKey: Self.audioModeKey) ?? "") ?? .auto
        spatialAudio = UserDefaults.standard.bool(forKey: Self.spatialAudioKey)
        if UserDefaults.standard.object(forKey: Self.spatialAudioFollowsScreenKey) != nil {
            spatialAudioFollowsScreen = UserDefaults.standard.bool(forKey: Self.spatialAudioFollowsScreenKey)
        } else {
            spatialAudioFollowsScreen = true
        }
    }

    // MARK: - Saving

    private func save() {
        guard !isLoading else { return }
        dataManager.saveSettings(
            withBitrate: bitrateMbps * 1000,
            framerate: frameRate,
            height: Int(resolution.height),
            width: Int(resolution.width),
            audioConfig: Self.audioConfigValue(for: audioMode),
            onscreenControls: 0,
            optimizeGames: optimizeGameSettings,
            multiController: multiController,
            swapABXYButtons: swapABXY,
            audioOnPC: playAudioOnPC,
            preferredCodec: codec.officialValue,
            useFramePacing: framePacing,
            enableHdr: hdrEnabled,
            btMouseSupport: true,
            absoluteTouchMode: mouseMode == .absolute,
            statsOverlay: showStats
        )
        UserDefaults.standard.set(audioMode.rawValue, forKey: Self.audioModeKey)
        UserDefaults.standard.set(spatialAudio, forKey: Self.spatialAudioKey)
        UserDefaults.standard.set(spatialAudioFollowsScreen, forKey: Self.spatialAudioFollowsScreenKey)
    }

    private static func audioConfigValue(for mode: AudioMode) -> Int {
        switch mode {
        case .auto, .stereo:
            return (0x3 << 16) | (2 << 8) | 0xCA
        case .surround51:
            return (0x3F << 16) | (6 << 8) | 0xCA
        case .surround71:
            return (0x63F << 16) | (8 << 8) | 0xCA
        }
    }

    static var maximumOutputChannels: Int {
        Int(AVAudioSession.sharedInstance().maximumOutputNumberOfChannels)
    }
}

private extension CodecPreference {
    init(officialValue: Int) {
        switch officialValue {
        case 1: self = .h264
        case 2: self = .hevc
        case 3: self = .av1
        default: self = .auto
        }
    }

    var officialValue: UInt32 {
        switch self {
        case .auto: return 0
        case .h264: return 1
        case .hevc: return 2
        case .av1: return 3
        }
    }
}

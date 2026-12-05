//
//  StreamPictureGeometryTests.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

import AVFoundation
import CoreMedia
import simd
import Spatial
import VideoToolbox
import XCTest
@testable import MoonlightVision

final class StreamPictureGeometryTests: XCTestCase {
    func testStandardModeUsesFullFrameAspect() {
        XCTAssertEqual(
            StreamPictureGeometry.aspectRatio(width: 3840, height: 1080, mode: .standard2D),
            32.0 / 9.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            StreamPictureGeometry.aspectRatio(width: 1920, height: 1080, mode: .standard2D),
            16.0 / 9.0,
            accuracy: 0.0001
        )
    }

    func testSideBySideUsesHalfWidthFor32by9Frames() {
        XCTAssertEqual(
            StreamPictureGeometry.aspectRatio(width: 3840, height: 1080, mode: .sideBySide3D),
            16.0 / 9.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            StreamPictureGeometry.aspectRatio(width: 5120, height: 1440, mode: .sideBySide3D),
            16.0 / 9.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            StreamPictureGeometry.aspectRatio(width: 2560, height: 720, mode: .sideBySide3D),
            16.0 / 9.0,
            accuracy: 0.0001
        )
    }

    func testSideBySideLeavesOtherFramesAlone() {
        XCTAssertEqual(
            StreamPictureGeometry.aspectRatio(width: 1920, height: 1080, mode: .sideBySide3D),
            16.0 / 9.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            StreamPictureGeometry.aspectRatio(width: 3440, height: 1440, mode: .sideBySide3D),
            3440.0 / 1440.0,
            accuracy: 0.0001
        )
    }

    func testDegenerateSizeFallsBackToSixteenByNine() {
        XCTAssertEqual(
            StreamPictureGeometry.aspectRatio(width: 0, height: 0, mode: .standard2D),
            16.0 / 9.0,
            accuracy: 0.0001
        )
    }

    func testSideBySideFrameDetection() {
        XCTAssertTrue(StreamPictureGeometry.isSideBySideFrame(width: 3840, height: 1080))
        XCTAssertTrue(StreamPictureGeometry.isSideBySideFrame(width: 5120, height: 1440))
        XCTAssertFalse(StreamPictureGeometry.isSideBySideFrame(width: 1920, height: 1080))
        XCTAssertFalse(StreamPictureGeometry.isSideBySideFrame(width: 3440, height: 1440))
        XCTAssertFalse(StreamPictureGeometry.isSideBySideFrame(width: 0, height: 1080))
    }

    func testDisplayedFractionCompressesSbSPicture() {
        let sbs = StreamInputSize(
            hostWidth: 3840,
            hostHeight: 1080,
            displayedWidth: 1920,
            displayedHeight: 1080
        )
        XCTAssertEqual(sbs.displayedFractionX, 0.5, accuracy: 0.0001)

        let standard = StreamInputSize(
            hostWidth: 1920,
            hostHeight: 1080,
            displayedWidth: 1920,
            displayedHeight: 1080
        )
        XCTAssertEqual(standard.displayedFractionX, 1.0, accuracy: 0.0001)
    }
}

final class HDRColorMathTests: XCTestCase {
    private func decode(_ yuv: SIMD3<Float>, matrixType: UInt32, isFullRange: Bool, is10Bit: Bool) -> SIMD3<Float> {
        let (m, offset) = buildYUVMatrix(matrixType: matrixType, isFullRange: isFullRange, is10Bit: is10Bit)
        return m * (yuv - offset)
    }

    private func encodeBT2020NCL(_ rgb: SIMD3<Float>, isFullRange: Bool, is10Bit: Bool) -> SIMD3<Float> {
        let kr: Float = 0.2627
        let kg: Float = 0.6780
        let kb: Float = 0.0593
        let y = kr * rgb.x + kg * rgb.y + kb * rgb.z
        let cb = (rgb.z - y) / (2.0 * (1.0 - kb))
        let cr = (rgb.x - y) / (2.0 * (1.0 - kr))
        if is10Bit {
            let maxVal: Float = 65535.0
            if isFullRange {
                return SIMD3<Float>(
                    (y * 1023.0 * 64.0) / maxVal,
                    ((cb * 1023.0 + 512.0) * 64.0) / maxVal,
                    ((cr * 1023.0 + 512.0) * 64.0) / maxVal
                )
            } else {
                return SIMD3<Float>(
                    ((64.0 + y * 876.0) * 64.0) / maxVal,
                    ((512.0 + cb * 896.0) * 64.0) / maxVal,
                    ((512.0 + cr * 896.0) * 64.0) / maxVal
                )
            }
        } else {
            if isFullRange {
                return SIMD3<Float>(y, cb + 128.0 / 255.0, cr + 128.0 / 255.0)
            } else {
                return SIMD3<Float>(
                    (16.0 + y * 219.0) / 255.0,
                    (128.0 + cb * 224.0) / 255.0,
                    (128.0 + cr * 224.0) / 255.0
                )
            }
        }
    }

    private func encodeLimited8Bit(_ rgb: SIMD3<Float>, kr: Float, kb: Float) -> SIMD3<Float> {
        let kg = 1.0 - kr - kb
        let y = kr * rgb.x + kg * rgb.y + kb * rgb.z
        let cb = (rgb.z - y) / (2.0 * (1.0 - kb))
        let cr = (rgb.x - y) / (2.0 * (1.0 - kr))
        return SIMD3<Float>(
            (16.0 + y * 219.0) / 255.0,
            (128.0 + cb * 224.0) / 255.0,
            (128.0 + cr * 224.0) / 255.0
        )
    }

    func testBT2020Limited10BitRoundTrip() {
        let black = decode(
            SIMD3<Float>((64.0 * 64.0) / 65535.0, (512.0 * 64.0) / 65535.0, (512.0 * 64.0) / 65535.0),
            matrixType: 1, isFullRange: false, is10Bit: true
        )
        XCTAssertEqual(black.x, 0, accuracy: 1e-4)
        XCTAssertEqual(black.y, 0, accuracy: 1e-4)
        XCTAssertEqual(black.z, 0, accuracy: 1e-4)

        let white = decode(
            SIMD3<Float>((940.0 * 64.0) / 65535.0, (512.0 * 64.0) / 65535.0, (512.0 * 64.0) / 65535.0),
            matrixType: 1, isFullRange: false, is10Bit: true
        )
        XCTAssertEqual(white.x, 1, accuracy: 1e-4)
        XCTAssertEqual(white.y, 1, accuracy: 1e-4)
        XCTAssertEqual(white.z, 1, accuracy: 1e-4)

        // Neutral gray must have zero green tint (R == G == B)
        let gray = decode(
            SIMD3<Float>((502.0 * 64.0) / 65535.0, (512.0 * 64.0) / 65535.0, (512.0 * 64.0) / 65535.0),
            matrixType: 1, isFullRange: false, is10Bit: true
        )
        XCTAssertEqual(gray.x, gray.y, accuracy: 1e-5)
        XCTAssertEqual(gray.y, gray.z, accuracy: 1e-5)

        for target in [SIMD3<Float>(1, 0, 0), SIMD3<Float>(0, 1, 0), SIMD3<Float>(0, 0, 1)] {
            let yuv = encodeBT2020NCL(target, isFullRange: false, is10Bit: true)
            let rgb = decode(yuv, matrixType: 1, isFullRange: false, is10Bit: true)
            XCTAssertEqual(rgb.x, target.x, accuracy: 1e-3)
            XCTAssertEqual(rgb.y, target.y, accuracy: 1e-3)
            XCTAssertEqual(rgb.z, target.z, accuracy: 1e-3)
        }
    }

    func testBT2020Full10BitEndpoints() {
        let black = decode(
            SIMD3<Float>(0, (512.0 * 64.0) / 65535.0, (512.0 * 64.0) / 65535.0),
            matrixType: 1, isFullRange: true, is10Bit: true
        )
        XCTAssertEqual(black.x, 0, accuracy: 1e-4)
        XCTAssertEqual(black.y, 0, accuracy: 1e-4)
        XCTAssertEqual(black.z, 0, accuracy: 1e-4)

        let white = decode(
            SIMD3<Float>((1023.0 * 64.0) / 65535.0, (512.0 * 64.0) / 65535.0, (512.0 * 64.0) / 65535.0),
            matrixType: 1, isFullRange: true, is10Bit: true
        )
        XCTAssertEqual(white.x, 1, accuracy: 1e-4)
        XCTAssertEqual(white.y, 1, accuracy: 1e-4)
        XCTAssertEqual(white.z, 1, accuracy: 1e-4)
    }

    func testBT709AndBT601Limited8BitRoundTrip() {
        let primaries = [SIMD3<Float>(0, 0, 0), SIMD3<Float>(1, 1, 1), SIMD3<Float>(1, 0, 0), SIMD3<Float>(0, 1, 0), SIMD3<Float>(0, 0, 1)]
        for target in primaries {
            let yuv709 = encodeLimited8Bit(target, kr: 0.2126, kb: 0.0722)
            let rgb709 = decode(yuv709, matrixType: 0, isFullRange: false, is10Bit: false)
            XCTAssertEqual(rgb709.x, target.x, accuracy: 1e-3)
            XCTAssertEqual(rgb709.y, target.y, accuracy: 1e-3)
            XCTAssertEqual(rgb709.z, target.z, accuracy: 1e-3)

            let yuv601 = encodeLimited8Bit(target, kr: 0.299, kb: 0.114)
            let rgb601 = decode(yuv601, matrixType: 2, isFullRange: false, is10Bit: false)
            XCTAssertEqual(rgb601.x, target.x, accuracy: 1e-3)
            XCTAssertEqual(rgb601.y, target.y, accuracy: 1e-3)
            XCTAssertEqual(rgb601.z, target.z, accuracy: 1e-3)
        }
    }

    func testHDRHeadroomDefaultAndClamp() {
        XCTAssertEqual(StreamSettingsStore.HDRDefault.highlightHeadroom, 2.0, accuracy: 1e-6)
        XCTAssertEqual(StreamSettingsStore.HDRDefault.sdrWhiteNits, 239.8, accuracy: 1e-6)

        let trim = StreamHDRTrimState()
        XCTAssertEqual(trim.headroomSnapshot, 2.0, accuracy: 1e-6)
        XCTAssertEqual(trim.sdrWhiteSnapshot, 239.8, accuracy: 1e-4)

        trim.setHighlightHeadroom(0.5)
        XCTAssertEqual(trim.headroomSnapshot, 1.1, accuracy: 1e-6)

        trim.setHighlightHeadroom(8.0)
        XCTAssertEqual(trim.headroomSnapshot, 4.0, accuracy: 1e-6)

        trim.setHighlightHeadroom(2.5)
        XCTAssertEqual(trim.headroomSnapshot, 2.5, accuracy: 1e-6)
    }

    @MainActor
    func testAudioModeAndSpatialAudioSurviveReload() {
        let store = StreamSettingsStore.shared
        let originalAudioMode = store.audioMode
        let originalSpatialAudio = store.spatialAudio
        defer {
            store.audioMode = originalAudioMode
            store.spatialAudio = originalSpatialAudio
        }

        store.audioMode = .stereo
        store.spatialAudio = true
        store.reloadOfficialSettings()
        XCTAssertEqual(store.audioMode, .stereo)
        XCTAssertTrue(store.spatialAudio)

        store.audioMode = .surround71
        store.spatialAudio = false
        store.reloadOfficialSettings()
        XCTAssertEqual(store.audioMode, .surround71)
        XCTAssertFalse(store.spatialAudio)
    }
}

final class CurvedPlaneMeshTests: XCTestCase {
    func testCurvatureRadiusRange() {
        XCTAssertEqual(StreamVideoPlaneMesh.curvatureRadius(for: 0), 4.5, accuracy: 1e-5)
        XCTAssertEqual(StreamVideoPlaneMesh.curvatureRadius(for: 0.5), 2.65, accuracy: 1e-5)
        XCTAssertEqual(StreamVideoPlaneMesh.curvatureRadius(for: 1.0), 0.8, accuracy: 1e-5)
    }

    func testDeepCurvatureRealMeterGeometry() {
        let width: Float = 1.6
        let aspect: Float = 9.0 / 16.0
        let base = StreamVideoPlaneMesh.Geometry(
            aspect: aspect,
            cornerRadiusFraction: 0,
            curvatureFraction: 1.0,
            physicalWidth: width,
            depthPlacement: .recessed
        )
        let metrics = StreamVideoPlaneMesh.metrics(for: base)
        let expectedArcAngle: Float = 2.0
        let expectedRadius: Float = 0.8
        let expectedSagitta: Float = expectedRadius * (1 - cos(expectedArcAngle * 0.5))
        let expectedChord: Float = 2 * expectedRadius * sin(expectedArcAngle * 0.5)
        XCTAssertEqual(metrics.arcAngle, expectedArcAngle, accuracy: 1e-4)
        XCTAssertEqual(metrics.radius, expectedRadius, accuracy: 1e-4)
        XCTAssertEqual(metrics.sagitta, expectedSagitta, accuracy: 1e-4)

        func bounds(for placement: StreamVideoPlaneMesh.DepthPlacement) -> (min: SIMD3<Float>, max: SIMD3<Float>) {
            var g = base
            g.depthPlacement = placement
            var minV = SIMD3<Float>(repeating: .infinity)
            var maxV = SIMD3<Float>(repeating: -.infinity)
            StreamVideoPlaneMesh.forEachVertex(g) { vertex in
                minV = simd_min(minV, vertex.position)
                maxV = simd_max(maxV, vertex.position)
            }
            return (minV, maxV)
        }

        let recessed = bounds(for: .recessed)
        XCTAssertEqual(recessed.min.z, -expectedSagitta, accuracy: 1e-4)
        XCTAssertEqual(recessed.max.z, 0, accuracy: 1e-4)
        XCTAssertEqual(recessed.max.x - recessed.min.x, expectedChord, accuracy: 1e-3)
        XCTAssertEqual(recessed.max.y - recessed.min.y, width * aspect, accuracy: 1e-4)

        let forward = bounds(for: .forward)
        XCTAssertEqual(forward.min.z, 0, accuracy: 1e-4)
        XCTAssertEqual(forward.max.z, expectedSagitta, accuracy: 1e-4)

        let centered = bounds(for: .centered)
        XCTAssertEqual(centered.min.z, -expectedSagitta * 0.5, accuracy: 1e-4)
        XCTAssertEqual(centered.max.z, expectedSagitta * 0.5, accuracy: 1e-4)
    }

    func testSurfacePointMatchesVertices() {
        let width: Float = 1.6
        let base = StreamVideoPlaneMesh.Geometry(
            aspect: 9.0 / 16.0,
            cornerRadiusFraction: 0,
            curvatureFraction: 1.0,
            physicalWidth: width,
            depthPlacement: .recessed
        )
        let expectedRadius: Float = 0.8
        let expectedSagitta: Float = expectedRadius * (1 - cos(1.0))
        let expectedChord: Float = 2 * expectedRadius * sin(1.0)

        let recessedCenter = StreamVideoPlaneMesh.surfacePoint(u: 0.5, v: 0.5, geometry: base)
        XCTAssertEqual(recessedCenter.x, 0, accuracy: 1e-5)
        XCTAssertEqual(recessedCenter.y, 0, accuracy: 1e-5)
        XCTAssertEqual(recessedCenter.z, -expectedSagitta, accuracy: 1e-4)

        let recessedLeft = StreamVideoPlaneMesh.surfacePoint(u: 0, v: 0.5, geometry: base)
        let recessedRight = StreamVideoPlaneMesh.surfacePoint(u: 1, v: 0.5, geometry: base)
        XCTAssertEqual(recessedLeft.z, 0, accuracy: 1e-4)
        XCTAssertEqual(recessedRight.z, 0, accuracy: 1e-4)
        XCTAssertEqual(recessedRight.x - recessedLeft.x, expectedChord, accuracy: 1e-3)

        var forwardGeom = base
        forwardGeom.depthPlacement = .forward
        let forwardCenter = StreamVideoPlaneMesh.surfacePoint(u: 0.5, v: 0.5, geometry: forwardGeom)
        XCTAssertEqual(forwardCenter.z, 0, accuracy: 1e-4)
        let forwardLeft = StreamVideoPlaneMesh.surfacePoint(u: 0, v: 0.5, geometry: forwardGeom)
        XCTAssertEqual(forwardLeft.z, expectedSagitta, accuracy: 1e-4)
    }

    func testNormalizedUVRoundTripAcrossCurvature() {
        let samples: [SIMD2<Float>] = [
            SIMD2(0, 0),
            SIMD2(1, 0),
            SIMD2(0, 1),
            SIMD2(1, 1),
            SIMD2(0.5, 0.5),
            SIMD2(0.25, 0.75)
        ]
        let curvatures: [Float] = [0.0, 0.81, 1.0]
        let placements: [StreamVideoPlaneMesh.DepthPlacement] = [.recessed, .forward, .centered]

        for curvature in curvatures {
            for placement in placements {
                let geom = StreamVideoPlaneMesh.Geometry(
                    aspect: 9.0 / 16.0,
                    cornerRadiusFraction: 0,
                    curvatureFraction: curvature,
                    physicalWidth: 1.6,
                    depthPlacement: placement
                )
                for expected in samples {
                    let pos = StreamVideoPlaneMesh.surfacePoint(u: expected.x, v: expected.y, geometry: geom)
                    let actual = StreamVideoPlaneMesh.normalizedUV(fromMeshPosition: pos, geometry: geom)
                    XCTAssertEqual(actual.x, expected.x, accuracy: 1e-4)
                    XCTAssertEqual(actual.y, expected.y, accuracy: 1e-4)
                }
            }
        }
    }

    func testNormalizedUVFromLocalPoint3D() {
        let viewSize = CGSize(width: 1280, height: 720)
        let geom = StreamVideoPlaneMesh.Geometry(
            aspect: 9.0 / 16.0,
            cornerRadiusFraction: 0,
            curvatureFraction: 0,
            physicalWidth: 1.6,
            depthPlacement: .recessed
        )

        let topLeft = StreamVideoPlaneMesh.normalizedUV(
            fromLocalPoint3D: Point3D(x: 0, y: 0, z: 0),
            viewSize: viewSize,
            geometry: geom
        )
        XCTAssertEqual(topLeft.x, 0, accuracy: 1e-4)
        XCTAssertEqual(topLeft.y, 0, accuracy: 1e-4)

        let bottomRight = StreamVideoPlaneMesh.normalizedUV(
            fromLocalPoint3D: Point3D(x: 1280, y: 720, z: 0),
            viewSize: viewSize,
            geometry: geom
        )
        XCTAssertEqual(bottomRight.x, 1, accuracy: 1e-4)
        XCTAssertEqual(bottomRight.y, 1, accuracy: 1e-4)

        let center = StreamVideoPlaneMesh.normalizedUV(
            fromLocalPoint3D: Point3D(x: 640, y: 360, z: 0),
            viewSize: viewSize,
            geometry: geom
        )
        XCTAssertEqual(center.x, 0.5, accuracy: 1e-4)
        XCTAssertEqual(center.y, 0.5, accuracy: 1e-4)
    }

    func testInverseRadiusOverrideAnimatesSmoothly() {
        func sagitta(inverseRadius: Float) -> Float {
            let geom = StreamVideoPlaneMesh.Geometry(
                aspect: 9.0 / 16.0,
                cornerRadiusFraction: 0,
                curvatureFraction: 1.0,
                physicalWidth: 1.6,
                depthPlacement: .recessed,
                inverseRadiusOverride: inverseRadius
            )
            return StreamVideoPlaneMesh.metrics(for: geom).sagitta
        }

        let flat = sagitta(inverseRadius: 0)
        let r1600 = sagitta(inverseRadius: 0.625)
        let r800 = sagitta(inverseRadius: 1.25)

        XCTAssertEqual(flat, 0, accuracy: 1e-6)
        XCTAssertGreaterThan(r1600, flat)
        XCTAssertGreaterThan(r800, r1600)
        XCTAssertEqual(r800, 0.8 * (1 - cos(1.0)), accuracy: 1e-4)
    }

    func testRoundedCornerHasSmoothArcAtDefaultRadius() {
        let width: Float = 1.6
        let aspect: Float = 9.0 / 16.0
        let cornerRadiusFraction: Float = 0.012
        let cornerRadius = cornerRadiusFraction * width
        let halfWidth = width * 0.5
        let halfHeight = width * aspect * 0.5
        let cornerX = halfWidth - cornerRadius
        let cornerY = halfHeight - cornerRadius

        let geometry = StreamVideoPlaneMesh.Geometry(
            aspect: aspect,
            cornerRadiusFraction: cornerRadiusFraction,
            curvatureFraction: 0,
            physicalWidth: width,
            depthPlacement: .recessed
        )

        var quantizedAngles = Set<Int>()
        StreamVideoPlaneMesh.forEachVertex(geometry) { vertex in
            let p = vertex.position
            if p.x < -cornerX, p.y > cornerY {
                let dx = (-cornerX) - p.x
                let dy = p.y - cornerY
                let dist = hypot(dx, dy)
                XCTAssertLessThanOrEqual(dist, cornerRadius + 1e-4)
                if abs(dist - cornerRadius) < 1e-4 {
                    let angle = atan2(dy, dx)
                    quantizedAngles.insert(Int((angle / 0.02).rounded()))
                }
            }
        }

        XCTAssertGreaterThanOrEqual(quantizedAngles.count, 12)
    }
}

@MainActor
final class StreamSceneLifecycleTests: XCTestCase {
    func testSceneActivationBackgroundClassification() {
        XCTAssertFalse(StreamSessionModel.isBackgrounded(for: .unattached))
        XCTAssertFalse(StreamSessionModel.isBackgrounded(for: .foregroundActive))
        XCTAssertFalse(StreamSessionModel.isBackgrounded(for: .foregroundInactive))
        XCTAssertTrue(StreamSessionModel.isBackgrounded(for: .background))
    }

    func testSessionBackgroundFlagClearsWhenForegrounded() {
        let model = StreamSessionModel(host: TemporaryHost(), app: TemporaryApp())
        XCTAssertFalse(model.isBackgrounded)

        model.setBackgrounded(true)
        XCTAssertTrue(model.isBackgrounded)

        model.setBackgrounded(false)
        XCTAssertFalse(model.isBackgrounded)
    }
}

final class HLSCinemaPipelineTests: XCTestCase {
    @MainActor
    func testHLSCinemaModeSettingPersistsAndResets() {
        let store = StreamSettingsStore.shared
        let original = store.hlsCinemaMode
        defer { store.hlsCinemaMode = original }

        store.hlsCinemaMode = true
        XCTAssertTrue(UserDefaults.standard.bool(forKey: "mv.hlsCinemaMode"))
        XCTAssertTrue(StreamRestartSettings(store).hlsCinemaMode)

        store.reset()
        XCTAssertFalse(store.hlsCinemaMode)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: "mv.hlsCinemaMode"))
    }

    func testSegmentStorePlaylistsAndByteRangeParsing() {
        let expectation = expectation(description: "readyURL emitted")
        var receivedURL: URL?
        let store = HLSCinemaSegmentStore(minSegmentsBeforeReady: 2) { url in
            receivedURL = url
            expectation.fulfill()
        }
        store.configureStream(width: 3840, height: 2160, frameRate: 120)
        store.setServerPort(45678)
        store.setAudioExpected(true)

        let initV = Data([0x00, 0x01, 0x02, 0x03])
        let initA = Data([0x10, 0x11, 0x12, 0x13])
        store.setInitSegment(initV, kind: .video, generation: 1)
        store.setInitSegment(initA, kind: .audio, generation: 1)
        store.appendSegment(Data(repeating: 0xAA, count: 16), duration: 0.5, kind: .video, generation: 1)
        // Still waiting for second video segment + audio segment.
        XCTAssertNil(receivedURL)

        store.appendSegment(Data(repeating: 0xBB, count: 16), duration: 0.5, kind: .audio, generation: 1)
        store.appendSegment(Data(repeating: 0xCC, count: 16), duration: 0.5, kind: .video, generation: 1)
        wait(for: [expectation], timeout: 1.0)
        XCTAssertEqual(receivedURL?.absoluteString, "http://127.0.0.1:45678/master.m3u8")

        let master = String(data: store.asset(for: "/master.m3u8")!.data, encoding: .utf8)!
        XCTAssertTrue(master.contains("RESOLUTION=3840x2160"))
        XCTAssertTrue(master.contains("FRAME-RATE=120"))
        XCTAssertTrue(master.contains("URI=\"audio.m3u8\""))

        let videoPlaylist = String(data: store.asset(for: "/video.m3u8")!.data, encoding: .utf8)!
        XCTAssertTrue(videoPlaylist.contains("#EXT-X-MAP:URI=\"init_v_1.mp4\""))
        XCTAssertTrue(videoPlaylist.contains("v_1_0.m4s"))
        XCTAssertTrue(videoPlaylist.contains("v_1_1.m4s"))

        // Verify byte range helper used by local HTTP server.
        XCTAssertEqual(HLSCinemaHTTPServer.parseByteRange("Range: bytes=0-1", totalLength: 10), 0..<2)
        XCTAssertEqual(HLSCinemaHTTPServer.parseByteRange("Range: bytes=4-", totalLength: 10), 4..<10)
        XCTAssertEqual(HLSCinemaHTTPServer.parseByteRange("Range: bytes=-3", totalLength: 10), 7..<10)
    }

    func testHTTPServerServesPlaylistAndSegmentsOverLoopback() async throws {
        let readyExp = expectation(description: "HTTP server ready")
        let box = LockBox<URL?>(nil)
        let store = HLSCinemaSegmentStore(minSegmentsBeforeReady: 1) { url in
            box.set(url)
            readyExp.fulfill()
        }
        store.configureStream(width: 1920, height: 1080, frameRate: 60)
        store.setInitSegment(Data([0x66, 0x74, 0x79, 0x70]), kind: .video, generation: 0)
        store.appendSegment(Data([0x6D, 0x6F, 0x6F, 0x66, 0x01, 0x02]), duration: 0.5, kind: .video, generation: 0)

        let server = HLSCinemaHTTPServer(store: store)
        server.start()
        defer { server.stop() }

        await fulfillment(of: [readyExp], timeout: 3.0)
        let masterURL = try XCTUnwrap(box.get())
        let (masterData, masterResp) = try await URLSession.shared.data(from: masterURL)
        XCTAssertEqual((masterResp as? HTTPURLResponse)?.statusCode, 200)
        let masterText = try XCTUnwrap(String(data: masterData, encoding: .utf8))
        XCTAssertTrue(masterText.contains("video.m3u8"))

        let segmentURL = masterURL.deletingLastPathComponent().appendingPathComponent("v_0_0.m4s")
        var rangeReq = URLRequest(url: segmentURL)
        rangeReq.setValue("bytes=0-3", forHTTPHeaderField: "Range")
        let (rangeData, rangeResp) = try await URLSession.shared.data(for: rangeReq)
        XCTAssertEqual((rangeResp as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(rangeData, Data([0x6D, 0x6F, 0x6F, 0x66]))
    }

    func testAudioTrackMuxerEmitsInitAndMediaSegments() throws {
        let initExp = expectation(description: "audio init segment")
        let segExp = expectation(description: "audio media segment")
        let store = HLSCinemaSegmentStore(minSegmentsBeforeReady: 1)
        store.setAudioExpected(true)

        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        var fmt: CMAudioFormatDescription?
        let fmtStatus = withUnsafePointer(to: &layout) { ptr in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: MemoryLayout<AudioChannelLayout>.size,
                layout: ptr,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &fmt
            )
        }
        XCTAssertEqual(fmtStatus, noErr)
        let layoutData = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
        let muxer = try XCTUnwrap(
            HLSCinemaTrackMuxer(
                kind: .audio,
                generation: 0,
                store: store,
                mediaType: .audio,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000.0,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 192_000,
                    AVChannelLayoutKey: layoutData
                ],
                sourceFormatHint: fmt,
                segmentDurationSeconds: 0.5
            )
        )
        defer { muxer.stop() }

        let samples = [Float](repeating: 0.0, count: 960 * 2)
        for i in 0..<35 {
            var block: CMBlockBuffer?
            let byteCount = samples.count * MemoryLayout<Float>.size
            XCTAssertEqual(
                CMBlockBufferCreateWithMemoryBlock(
                    allocator: kCFAllocatorDefault,
                    memoryBlock: nil,
                    blockLength: byteCount,
                    blockAllocator: kCFAllocatorDefault,
                    customBlockSource: nil,
                    offsetToData: 0,
                    dataLength: byteCount,
                    flags: kCMBlockBufferAssureMemoryNowFlag,
                    blockBufferOut: &block
                ),
                kCMBlockBufferNoErr
            )
            if let block {
                _ = samples.withUnsafeBytes { raw in
                    CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount)
                }
                var sb: CMSampleBuffer?
                let pts = CMTime(value: Int64(i * 960), timescale: 48_000)
                XCTAssertEqual(
                    CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                        allocator: kCFAllocatorDefault,
                        dataBuffer: block,
                        formatDescription: fmt!,
                        sampleCount: 960,
                        presentationTimeStamp: pts,
                        packetDescriptions: nil,
                        sampleBufferOut: &sb
                    ),
                    noErr
                )
                if let sb {
                    XCTAssertTrue(muxer.append(sb))
                }
            }
        }

        // Wait briefly for AVAssetWriter delegate callback to emit init + segment.
        let deadline = Date().addingTimeInterval(3.0)
        var gotInit = false
        var gotSeg = false
        while Date() < deadline && (!gotInit || !gotSeg) {
            if !gotInit, store.asset(for: "/init_a_0.mp4") != nil {
                gotInit = true
                initExp.fulfill()
            }
            if !gotSeg, store.asset(for: "/audio.m3u8") != nil {
                gotSeg = true
                segExp.fulfill()
            }
            if !gotInit || !gotSeg {
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            }
        }
        wait(for: [initExp, segExp], timeout: 0.5)
    }

    func testVideoTrackMuxerEmitsInitAndMediaSegmentsForHEVC() throws {
        let store = HLSCinemaSegmentStore(minSegmentsBeforeReady: 2)
        store.configureStream(width: 640, height: 360, frameRate: 60)

        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: 640,
            height: 360,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            throw XCTSkip("HEVC VTCompressionSession unavailable: \(status)")
        }
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 30 as CFNumber)

        var muxer: HLSCinemaTrackMuxer?
        var appendedCount = 0

        for i in 0..<75 {
            var pixelBuffer: CVPixelBuffer?
            let pbStatus = CVPixelBufferCreate(
                kCFAllocatorDefault,
                640,
                360,
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                nil,
                &pixelBuffer
            )
            XCTAssertEqual(pbStatus, kCVReturnSuccess)
            guard let pixelBuffer else { continue }

            let pts = CMTime(value: Int64(i) * 1_000_000 / 60, timescale: 1_000_000)
            let frameProps: CFDictionary? = (i % 30 == 0)
                ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
                : nil

            let encodeStatus = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: pts,
                duration: .invalid,
                frameProperties: frameProps,
                infoFlagsOut: nil
            ) { status, _, sampleBuffer in
                guard status == noErr, let sampleBuffer,
                      let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) else {
                    return
                }
                if muxer == nil {
                    muxer = HLSCinemaTrackMuxer(
                        kind: .video,
                        generation: 0,
                        store: store,
                        mediaType: .video,
                        outputSettings: nil,
                        sourceFormatHint: formatDesc,
                        segmentDurationSeconds: 0.5
                    )
                }
                if muxer?.append(sampleBuffer) == true {
                    appendedCount += 1
                }
            }
            XCTAssertEqual(encodeStatus, noErr)
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)

        XCTAssertGreaterThan(appendedCount, 0)

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline && store.asset(for: "/video.m3u8") == nil {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertNotNil(store.asset(for: "/init_v_0.mp4"), "Video init segment should be emitted")
        let playlistData = store.asset(for: "/video.m3u8")?.data
        let playlist = playlistData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        XCTAssertTrue(playlist.contains("v_0_0.m4s"), "Expected v_0_0.m4s in playlist: \(playlist)")
        muxer?.stop()
    }

    func testHLSCinemaVideoRendererEmitsReadyURLFromAnnexBFrames() throws {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: 640,
            height: 360,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            throw XCTSkip("HEVC VTCompressionSession unavailable: \(status)")
        }
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 30 as CFNumber)

        let readyExp = expectation(description: "HLSCinemaVideoRenderer readyURL")
        let urlBox = LockBox<URL?>(nil)
        let callbacks = DummyConnectionCallbacks()
        let renderer = HLSCinemaVideoRenderer(callbacks: callbacks, enablePullLoop: false) { url in
            urlBox.set(url)
            readyExp.fulfill()
        }
        renderer.setup(withVideoFormat: Int32(VIDEO_FORMAT_H265), width: 640, height: 360, frameRate: 60)
        renderer.start()
        defer { renderer.stop() }

        for i in 0..<80 {
            var pixelBuffer: CVPixelBuffer?
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                640,
                360,
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                nil,
                &pixelBuffer
            )
            guard let pixelBuffer else { continue }
            let ptsUs = UInt64(i) * 16_667
            let pts = CMTime(value: Int64(ptsUs), timescale: 1_000_000)
            let frameProps: CFDictionary? = (i % 30 == 0)
                ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
                : nil

            VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: pts,
                duration: .invalid,
                frameProperties: frameProps,
                infoFlagsOut: nil
            ) { status, _, sampleBuffer in
                guard status == noErr, let sampleBuffer else { return }
                let isIDR = (i % 30 == 0)
                var decodeUnit = DECODE_UNIT()
                decodeUnit.frameType = isIDR ? Int32(FRAME_TYPE_IDR) : Int32(FRAME_TYPE_PFRAME)
                decodeUnit.presentationTimeUs = ptsUs

                if isIDR, let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
                    var count = 0
                    CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                    for p in 0..<count {
                        var ptr: UnsafePointer<UInt8>?
                        var size = 0
                        if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: p, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                           let ptr {
                            var nal = [UInt8]([0, 0, 0, 1]) + Array(UnsafeBufferPointer(start: ptr, count: size))
                            let bufType: Int32 = switch p {
                            case 0: Int32(BUFFER_TYPE_VPS)
                            case 1: Int32(BUFFER_TYPE_SPS)
                            default: Int32(BUFFER_TYPE_PPS)
                            }
                            nal.withUnsafeMutableBufferPointer { buf in
                                _ = renderer.submitDecodeBuffer(buf.baseAddress, length: Int32(buf.count), bufferType: bufType, decode: &decodeUnit)
                            }
                        }
                    }
                }

                guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
                var totalLen = 0
                var dataPtr: UnsafeMutablePointer<Int8>?
                guard CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
                      let dataPtr else { return }
                let bytes = UnsafeRawPointer(dataPtr).assumingMemoryBound(to: UInt8.self)
                var annexB = Data()
                var offset = 0
                while offset + 4 <= totalLen {
                    let nalLen = (Int(bytes[offset]) << 24) | (Int(bytes[offset + 1]) << 16) | (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
                    offset += 4
                    guard nalLen > 0, offset + nalLen <= totalLen else { break }
                    annexB.append(contentsOf: [0, 0, 0, 1])
                    annexB.append(bytes.advanced(by: offset), count: nalLen)
                    offset += nalLen
                }
                let rawAlloc = UnsafeMutablePointer<UInt8>.allocate(capacity: annexB.count)
                annexB.copyBytes(to: rawAlloc, count: annexB.count)
                _ = renderer.submitDecodeBuffer(rawAlloc, length: Int32(annexB.count), bufferType: Int32(BUFFER_TYPE_PICDATA), decode: &decodeUnit)
            }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)

        // Feed audio PCM frames alongside video so master playlist includes audio.m3u8.
        let silentPCM = [Float](repeating: 0, count: 960 * 2)
        for _ in 0..<110 {
            silentPCM.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    renderer.appendAudioPCM(base, frameCount: 960, sampleRate: 48_000, channelCount: 2)
                }
            }
        }

        wait(for: [readyExp], timeout: 5.0)
        let streamURL = try XCTUnwrap(urlBox.get())

        // Verify AVPlayer can load and prepare the generated loopback HLS stream.
        let playerItem = AVPlayerItem(url: streamURL)
        let player = AVPlayer(playerItem: playerItem)
        player.automaticallyWaitsToMinimizeStalling = false
        let deadline = Date().addingTimeInterval(8.0)
        var frameIdx = 80
        while Date() < deadline && playerItem.status == .unknown {
            // Keep feeding both video and audio while AVPlayer buffers live segments.
            if frameIdx < 400 {
                let ptsUs = UInt64(frameIdx) * 16_667
                let pts = CMTime(value: Int64(ptsUs), timescale: 1_000_000)
                var pb: CVPixelBuffer?
                CVPixelBufferCreate(kCFAllocatorDefault, 640, 360, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb)
                if let pb {
                    let isIDR = (frameIdx % 30 == 0)
                    let fp: CFDictionary? = isIDR ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
                    VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid, frameProperties: fp, infoFlagsOut: nil) { status, _, sb in
                        guard status == noErr, let sb else { return }
                        var du = DECODE_UNIT()
                        du.frameType = isIDR ? Int32(FRAME_TYPE_IDR) : Int32(FRAME_TYPE_PFRAME)
                        du.presentationTimeUs = ptsUs
                        if isIDR, let fmt = CMSampleBufferGetFormatDescription(sb) {
                            var count = 0
                            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                            for p in 0..<count {
                                var ptr: UnsafePointer<UInt8>?
                                var size = 0
                                if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: p, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                                    var nal = [UInt8]([0, 0, 0, 1]) + Array(UnsafeBufferPointer(start: ptr, count: size))
                                    let bufType: Int32 = switch p {
                                    case 0: Int32(BUFFER_TYPE_VPS)
                                    case 1: Int32(BUFFER_TYPE_SPS)
                                    default: Int32(BUFFER_TYPE_PPS)
                                    }
                                    nal.withUnsafeMutableBufferPointer { buf in
                                        _ = renderer.submitDecodeBuffer(buf.baseAddress, length: Int32(buf.count), bufferType: bufType, decode: &du)
                                    }
                                }
                            }
                        }
                        guard let db = CMSampleBufferGetDataBuffer(sb) else { return }
                        var totalLen = 0
                        var dp: UnsafeMutablePointer<Int8>?
                        guard CMBlockBufferGetDataPointer(db, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &dp) == kCMBlockBufferNoErr, let dp else { return }
                        let bytes = UnsafeRawPointer(dp).assumingMemoryBound(to: UInt8.self)
                        var annexB = Data()
                        var off = 0
                        while off + 4 <= totalLen {
                            let nl = (Int(bytes[off]) << 24) | (Int(bytes[off + 1]) << 16) | (Int(bytes[off + 2]) << 8) | Int(bytes[off + 3])
                            off += 4
                            guard nl > 0, off + nl <= totalLen else { break }
                            annexB.append(contentsOf: [0, 0, 0, 1])
                            annexB.append(bytes.advanced(by: off), count: nl)
                            off += nl
                        }
                        let alloc = UnsafeMutablePointer<UInt8>.allocate(capacity: annexB.count)
                        annexB.copyBytes(to: alloc, count: annexB.count)
                        _ = renderer.submitDecodeBuffer(alloc, length: Int32(annexB.count), bufferType: Int32(BUFFER_TYPE_PICDATA), decode: &du)
                    }
                }
                silentPCM.withUnsafeBufferPointer { buf in
                    if let base = buf.baseAddress {
                        renderer.appendAudioPCM(base, frameCount: 960, sampleRate: 48_000, channelCount: 2)
                    }
                }
                frameIdx += 1
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(playerItem.status, .readyToPlay, "AVPlayer failed: \(String(describing: playerItem.error)) events=\(playerItem.errorLog()?.events.map(\.errorComment) ?? [])")
        player.playImmediately(atRate: 1.0)
        let playDeadline = Date().addingTimeInterval(2.0)
        while Date() < playDeadline && player.timeControlStatus != .playing {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(player.timeControlStatus, .playing)
        player.replaceCurrentItem(with: nil)
    }
}

private final class DummyConnectionCallbacks: NSObject, ConnectionCallbacks {
    func stageStarting(_ stageName: UnsafePointer<CChar>!) {}
    func stageComplete(_ stageName: UnsafePointer<CChar>!) {}
    func stageFailed(_ stageName: UnsafePointer<CChar>!, withError errorCode: Int32, portTestFlags: Int32) {}
    func connectionStarted() {}
    func connectionTerminated(_ errorCode: Int32) {}
    func launchFailed(_ message: String!) {}
    func videoContentShown() {}
    func rumble(_ controllerNumber: UInt16, lowFreqMotor: UInt16, highFreqMotor: UInt16) {}
    func connectionStatusUpdate(_ status: Int32) {}
    func setHdrMode(_ enabled: Bool) {}
    func rumbleTriggers(_ controllerNumber: UInt16, leftTrigger: UInt16, rightTrigger: UInt16) {}
    func setMotionEventState(_ controllerNumber: UInt16, motionType: UInt8, reportRateHz: UInt16) {}
    func setControllerLed(_ controllerNumber: UInt16, r: UInt8, g: UInt8, b: UInt8) {}
}

private final class LockBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

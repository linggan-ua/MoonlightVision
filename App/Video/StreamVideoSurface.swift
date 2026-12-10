//
//  StreamVideoSurface.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

@preconcurrency import RealityKit
import SwiftUI
import UIKit
import simd

/// The stream picture as a RealityKit plane inside the stream window.
///
/// The window video surface: the
/// RealityView is laid out in an aspect-fit rect, the plane is a rounded mesh
/// sized by measuring an invisible 100 pt ruler, and the decoder's drawable
/// queue is bound to a `TextureResource` from the scene update heartbeat.
/// In 2D the plane uses an unlit material; in 3D it switches to `SBSMaterial`,
/// whose camera-index switch samples the left half for the left eye and the
/// right half for the right eye.
///
/// The SBS confirmation card is a RealityKit attachment, not a SwiftUI sibling:
/// scene content renders in front of the window's 2D layer, so ordinary
/// overlays would sit behind the picture.
struct StreamVideoSurface: View {
    @Environment(\.surfaceSnappingInfo) private var surfaceSnappingInfo

    let texture: TextureResource
    let mailbox: StreamFrameMailbox
    let videoMode: VideoMode
    let streamWidth: Int
    let streamHeight: Int
    /// The host frame is already packed side-by-side (32:9 automatically, or
    /// any 3:1 frame when "Packed SBS Input" is on).
    let packedSBS: Bool
    /// Corner radius of the plane as a fraction of its width. 0 gives the
    /// picture square corners.
    let cornerRadiusFraction: Float
    /// Cylinder wrap as a fraction of 100% (4500R down to 800R). 0 keeps the picture flat.
    let curvatureFraction: Float
    /// Local cursor overlay shared with the input strategy.
    let localCursor: StreamLocalCursor
    let showLocalCursor: Bool
    /// True when the picture is shown as side-by-side: either the host packs
    /// two eyes or the user picked "SBS Only". Selects the SBS material.
    let sbsPresentation: Bool
    /// True when enabling 3D will run the on-device 2D→3D conversion instead of
    /// showing a frame-packed host stream.
    let localConversion: Bool
    let showSBSConfirm: Bool
    let onEnableSBS: () -> Void
    let onSBSOnly: () -> Void
    let onShow3DSettings: () -> Void
    let onCancelSBS: () -> Void
    var onContentReady: (() -> Void)? = nil
    var usesCurvedSpatialInput: Bool = false
    var onSpatialTouchEvent: ((_ id: SpatialEventCollection.Event.ID, _ phase: SpatialEventCollection.Event.Phase, _ uv: SIMD2<Float>) -> Void)? = nil
    var onSpatialPointerClick: (() -> Void)? = nil

    @State private var runtime = StreamVideoSurfaceRuntime()
    @State private var surfaceMaterial: ShaderGraphMaterial?
    @State private var animatedInverseRadius: Float = 0

    /// Height ÷ width of the plane for the current mode.
    private var screenAspect: Float {
        let aspect = StreamPictureGeometry.planeHeightToWidth(
            width: streamWidth,
            height: streamHeight,
            mode: videoMode,
            assumePacked: packedSBS
        )
        return Float(aspect)
    }

    /// Width ÷ height of the picture as displayed (16:9 for 32:9 Full-SBS in 3D,
    /// or native stream aspect otherwise).
    private var displayedAspect: Double {
        guard screenAspect > 0 else { return 16.0 / 9.0 }
        return 1.0 / Double(screenAspect)
    }

    private var depthPlacement: StreamVideoPlaneMesh.DepthPlacement {
        surfaceSnappingInfo.isSnapped ? .forward : .recessed
    }

    var body: some View {
        let _ = runtime.configure(
            screenAspect: screenAspect,
            videoMode: videoMode,
            sbsPresentation: sbsPresentation,
            showConfirmCard: showSBSConfirm,
            texture: texture
        )

        GeometryReader3D { proxy in
            let containerSize = CGSize(width: proxy.size.width, height: proxy.size.height)
            let fitSize = Self.calculateVideoSize(containerSize: containerSize, aspect: displayedAspect)

            ZStack {
                RealityView { content, attachments in
                    let containerExtents = content.convert(proxy.frame(in: .local), from: .local, to: .scene).extents
                    let physicalWidth = Self.physicalFitWidth(
                        containerExtents: containerExtents,
                        aspect: Float(displayedAspect)
                    )
                    setupRealityView(
                        content: content,
                        attachments: attachments,
                        initialPhysicalWidth: physicalWidth
                    )
                    _ = content.subscribe(to: SceneEvents.Update.self) { _ in
                        SceneTickMonitor.shared.tick()
                        if let frame = mailbox.collect() {
                            MainActor.assumeIsolated {
                                runtime.bind(frame)
                            }
                        }
                        MainActor.assumeIsolated {
                            runtime.updateConfirmCard()
                        }
                    }
                } update: { content, attachments in
                    let containerExtents = content.convert(proxy.frame(in: .local), from: .local, to: .scene).extents
                    let physicalWidth = Self.physicalFitWidth(
                        containerExtents: containerExtents,
                        aspect: Float(displayedAspect)
                    )
                    updateRealityView(
                        attachments: attachments,
                        size: fitSize,
                        physicalWidth: physicalWidth,
                        cursorPosition: localCursor.position,
                        cursorVisible: localCursor.visible && showLocalCursor
                    )
                } attachments: {
                    // The invisible ruler gives the window's points-to-meters factor.
                    Attachment(id: "calibrationRuler") {
                        Color.clear.frame(width: 100, height: 100)
                    }
                    Attachment(id: "localCursor") {
                        LocalCursorView()
                    }
                    Attachment(id: "sbsConfirm") {
                        if showSBSConfirm {
                            SBSConfirmCard(
                                localConversion: localConversion,
                                onEnable: onEnableSBS,
                                onSBSOnly: onSBSOnly,
                                onShowSettings: onShow3DSettings,
                                onCancel: onCancelSBS
                            )
                        } else {
                            Color.clear.frame(width: 1, height: 1)
                        }
                    }
                }
                .frame(width: fitSize.width, height: fitSize.height)
                .frame(depth: 0)
                .allowedDynamicRange(.high)
                .gesture(
                    SpatialEventGesture(coordinateSpace: .local)
                        .targetedToAnyEntity()
                        .onChanged { value in
                            handleSpatialEvents(value)
                        }
                        .onEnded { value in
                            handleSpatialEvents(value)
                        }
                )
            }
            .position(x: containerSize.width / 2, y: containerSize.height / 2)
        }
        .glassBackgroundEffect(displayMode: .never)
        .task { await setupMaterial() }
        .onChange(of: videoMode) { _, _ in
            runtime.updateScreenMaterial(
                videoMode: videoMode,
                sbsPresentation: sbsPresentation,
                material: surfaceMaterial,
                texture: texture
            )
        }
        .onChange(of: sbsPresentation) { _, _ in
            // "SBS Only" changes which material shows the picture without
            // changing the mode, so rebind here too.
            runtime.updateScreenMaterial(
                videoMode: videoMode,
                sbsPresentation: sbsPresentation,
                material: surfaceMaterial,
                texture: texture
            )
        }
        .onChange(of: ObjectIdentifier(texture)) { _, _ in
            // Toggling 3D or "SBS Only" replaces the texture resource, and the
            // material still points at the old one: its drawables stop being
            // updated, so the picture freezes (or goes black when the new
            // texture is still empty). Rebind on identity change.
            runtime.updateScreenMaterial(
                videoMode: videoMode,
                sbsPresentation: sbsPresentation,
                material: surfaceMaterial,
                texture: texture
            )
        }
        .onChange(of: curvatureFraction, initial: true) { oldValue, newValue in
            let target = StreamVideoPlaneMesh.targetInverseRadius(for: newValue)
            if abs(oldValue - newValue) < 0.0001 {
                animatedInverseRadius = target
            } else {
                withAnimation(.smooth(duration: 0.35)) {
                    animatedInverseRadius = target
                }
            }
        }
        .modifier(
            AnimatedCurvatureModifier(inverseRadius: animatedInverseRadius) { inverseRadius in
                runtime.updateCurvatureGeometry(
                    screenAspect: screenAspect,
                    cornerRadius: cornerRadiusFraction,
                    curvature: curvatureFraction,
                    inverseRadiusOverride: inverseRadius,
                    depthPlacement: depthPlacement
                )
            }
        )
        .onChange(of: depthPlacement) { _, value in
            runtime.updateCurvatureGeometry(
                screenAspect: screenAspect,
                cornerRadius: cornerRadiusFraction,
                curvature: curvatureFraction,
                inverseRadiusOverride: runtime.planeGeometry?.inverseRadiusOverride ?? animatedInverseRadius,
                depthPlacement: value
            )
        }
        .onChange(of: cornerRadiusFraction) { _, value in
            runtime.updateCurvatureGeometry(
                screenAspect: screenAspect,
                cornerRadius: value,
                curvature: curvatureFraction,
                inverseRadiusOverride: runtime.planeGeometry?.inverseRadiusOverride ?? animatedInverseRadius,
                depthPlacement: depthPlacement
            )
        }
        .onChange(of: usesCurvedSpatialInput, initial: true) { _, enabled in
            runtime.setCollisionEnabled(enabled)
        }
    }

    private func handleSpatialEvents(_ value: EntityTargetValue<SpatialEventCollection>) {
        guard usesCurvedSpatialInput,
              let screen = runtime.screen,
              value.entity === screen,
              let geometry = runtime.planeGeometry else { return }

        for event in value.gestureValue {
            if event.kind == .pointer {
                onSpatialPointerClick?()
            } else {
                let meshPos = value.convert(event.location3D, from: .local, to: screen)
                let uv = StreamVideoPlaneMesh.normalizedUV(fromMeshPosition: meshPos, geometry: geometry)
                onSpatialTouchEvent?(event.id, event.phase, uv)
            }
        }
    }

    // MARK: - RealityView

    private func setupRealityView(
        content: RealityViewContent,
        attachments: RealityViewAttachments,
        initialPhysicalWidth: Float
    ) {
        let aspect = screenAspect
        let resolvedWidth = initialPhysicalWidth > 0.01 ? initialPhysicalWidth : 1.4
        runtime.setInitialPhysicalWidth(resolvedWidth)
        let initialInverseRadius = StreamVideoPlaneMesh.targetInverseRadius(for: curvatureFraction)
        let geometry = StreamVideoPlaneMesh.Geometry(
            aspect: aspect,
            cornerRadiusFraction: cornerRadiusFraction,
            curvatureFraction: curvatureFraction,
            physicalWidth: resolvedWidth,
            depthPlacement: depthPlacement,
            inverseRadiusOverride: initialInverseRadius
        )
        let mesh: MeshResource
        do {
            let host = try StreamVideoPlaneMesh.Host(geometry: geometry)
            runtime.planeHost = host
            runtime.planeGeometry = geometry
            mesh = host.resource
            NSLog(
                "[Video] LowLevelMesh plane active (%d x %d), width=%.3fm bounds=%@",
                StreamVideoPlaneMesh.columns + 1,
                StreamVideoPlaneMesh.rows + 1,
                resolvedWidth,
                "\(host.resource.bounds)"
            )
        } catch {
            NSLog("[Video] LowLevelMesh plane failed: %@", "\(error)")
            if let resource = try? StreamVideoPlaneMesh.makeMesh(geometry) {
                runtime.planeGeometry = geometry
                mesh = resource
            } else {
                NSLog("%@", "[Video] Curved plane mesh failed, using a flat plane")
                mesh = .generatePlane(width: resolvedWidth, height: resolvedWidth * aspect)
            }
        }

        let entity = ModelEntity(mesh: mesh, materials: [StreamVideoMaterialFactory.unlit(texture: texture)])
        entity.position = .zero
        entity.scale = .one
        entity.components.set(InputTargetComponent(allowedInputTypes: .all))
        entity.components.set(CollisionComponent(shapes: []))
        content.add(entity)
        runtime.screen = entity
        runtime.setCollisionEnabled(usesCurvedSpatialInput)

        if let ruler = attachments.entity(for: "calibrationRuler") {
            ruler.components.set(OpacityComponent(opacity: 0))
            content.add(ruler)
            runtime.ruler = ruler
        }

        if let card = attachments.entity(for: "sbsConfirm") {
            entity.addChild(card)
            let centerPoint = StreamVideoPlaneMesh.surfacePoint(u: 0.5, v: 0.5, geometry: geometry)
            let cardZ = max(0, centerPoint.z) + StreamVideoSurfaceRuntime.confirmCardDepth
            card.position = [0, 0, cardZ]
            runtime.confirmCard = card
        }

        if let cursor = attachments.entity(for: "localCursor") {
            entity.addChild(cursor)
            cursor.isEnabled = false
            runtime.localCursor = cursor
        }

        runtime.updateScreenMaterial(
            videoMode: videoMode,
            sbsPresentation: sbsPresentation,
            material: surfaceMaterial,
            texture: texture
        )
        onContentReady?()
    }

    private func updateRealityView(
        attachments: RealityViewAttachments,
        size: CGSize,
        physicalWidth: Float,
        cursorPosition: CGPoint,
        cursorVisible: Bool
    ) {
        runtime.updateScene(
            size: size,
            physicalWidth: physicalWidth,
            screenAspect: screenAspect,
            cornerRadius: cornerRadiusFraction,
            curvature: curvatureFraction,
            inverseRadiusOverride: runtime.planeGeometry?.inverseRadiusOverride ?? animatedInverseRadius,
            depthPlacement: depthPlacement,
            cursorPosition: cursorPosition,
            cursorVisible: cursorVisible,
            showConfirmCard: showSBSConfirm,
            attachments: attachments
        )
    }

    private static func physicalFitWidth(
        containerExtents: SIMD3<Float>,
        aspect: Float
    ) -> Float {
        guard containerExtents.x > 0.01,
              containerExtents.y > 0.01,
              aspect.isFinite,
              aspect > 0 else { return 0 }
        let containerAspect = containerExtents.x / containerExtents.y
        if containerAspect > aspect {
            return containerExtents.y * aspect
        }
        return containerExtents.x
    }

    /// Aspect-fit rect for the displayed picture (single-eye aspect in packed
    /// SBS 3D, or full stream aspect otherwise): its width anchors the plane's scale.
    private static func calculateVideoSize(
        containerSize: CGSize,
        aspect: Double
    ) -> CGSize {
        guard aspect.isFinite, aspect > 0 else { return .zero }
        let displayAspect = CGFloat(aspect)
        let containerAspect = containerSize.width / max(containerSize.height, 1)

        if containerAspect > displayAspect {
            let height = containerSize.height
            return CGSize(width: height * displayAspect, height: height)
        } else {
            let width = containerSize.width
            return CGSize(width: width, height: width / displayAspect)
        }
    }

    // MARK: - Texture and material

    /// RealityKit still tone-maps ShaderGraph unlit surfaces by default, which
    /// lifts brightness, contrast and saturation compared with the system video
    /// layer. Video pixels are already display-referred, so opt out and pass
    /// them through unchanged.
    private static func disablingToneMapping(
        on material: ShaderGraphMaterial
    ) async -> ShaderGraphMaterial {
        if #available(visionOS 27.0, *) {
            var descriptor = material.program.descriptor
            descriptor.lightingModel = .unlit(isTonemappingEnabled: false)
            do {
                let program = try await ShaderGraphMaterial.Program(descriptor: descriptor)
                return ShaderGraphMaterial(program: program)
            } catch {
                NSLog("[Video] Failed to disable SBS tone mapping: %@", "\(error)")
                return material
            }
        } else {
            return material
        }
    }

    @MainActor
    private func setupMaterial() async {
        guard surfaceMaterial == nil else { return }
        do {
            var material = try await ShaderGraphMaterial(
                named: "/Root/SBSMaterial",
                from: "SBSMaterial.usda"
            )
            material = await Self.disablingToneMapping(on: material)
            try material.setParameter(name: "texture", value: .textureResource(texture))
            surfaceMaterial = material
            runtime.updateScreenMaterial(
                videoMode: videoMode,
                sbsPresentation: sbsPresentation,
                material: material,
                texture: texture
            )
        } catch {
            NSLog("[Video] Failed to load SBS material: %@", "\(error)")
        }
    }

}

/// Geometry of the window picture plane in physical meters. Rounded corners are
/// cut in the flat parameterised grid before each vertex is bent onto the
/// cylinder arc.
enum StreamVideoPlaneMesh {
    enum DepthPlacement: String, CaseIterable, Equatable {
        case recessed
        case forward
        case centered
    }

    struct Geometry: Equatable {
        var aspect: Float
        var cornerRadiusFraction: Float
        var curvatureFraction: Float
        /// Physical width of the plane in metres. Curvature uses a fixed arc
        /// radius, so resizing the window scales the total wrap angle.
        var physicalWidth: Float
        var depthPlacement: DepthPlacement = .recessed
        /// Smoothly animated inverse curvature (1 / radius in m⁻¹). When nil,
        /// curvature is derived directly from `curvatureFraction`.
        var inverseRadiusOverride: Float? = nil
    }

    static let columns = 128
    static let rows = 96
    static let colliderColumns = 32
    static let colliderRows = 16
    /// Safety cap below π so an ultra-wide window does not fold behind the viewer.
    static let maximumArcAngle: Float = .pi * 0.85
    /// Radius range in metres (4500R down to 800R).
    static let maximumCurvatureRadius: Float = 4.5
    static let minimumCurvatureRadius: Float = 0.8

    /// Fixed radius for a 0…1 curvature fraction.
    static func curvatureRadius(for fraction: Float) -> Float {
        let clamped = min(max(fraction, 0), 1)
        return maximumCurvatureRadius
            + (minimumCurvatureRadius - maximumCurvatureRadius) * clamped
    }

    /// Target inverse radius (1 / R in m⁻¹) for smooth Flat <-> Curved interpolation.
    static func targetInverseRadius(for fraction: Float) -> Float {
        let clamped = min(max(fraction, 0), 1)
        guard clamped > 0.0001 else { return 0 }
        return 1.0 / curvatureRadius(for: clamped)
    }

    /// True arc-length cylinder metrics (m, rad, m) for a geometry:
    /// `physicalWidth` specifies surface arc width so `arcWidth / height == 1 / aspect`
    /// stays undistorted at every curvature and window size.
    static func metrics(for geometry: Geometry) -> (radius: Float, arcAngle: Float, sagitta: Float) {
        let width = max(geometry.physicalWidth, 0.01)
        let kappa: Float
        if let override = geometry.inverseRadiusOverride {
            kappa = max(override, 0)
        } else {
            let curvature = min(max(geometry.curvatureFraction, 0), 1)
            kappa = curvature > 0.0001 ? 1.0 / curvatureRadius(for: curvature) : 0
        }
        guard kappa > 1e-4 else {
            return (.infinity, 0, 0)
        }
        let arcAngle = min(maximumArcAngle, width * kappa)
        guard arcAngle > 0.001 else {
            return (1 / kappa, 0, 0)
        }
        let radius = width / arcAngle
        let sagitta = radius * (1 - cos(arcAngle * 0.5))
        return (radius, arcAngle, sagitta)
    }

    private static func zOffset(placement: DepthPlacement, sagitta: Float) -> Float {
        switch placement {
        case .recessed:
            return -sagitta
        case .forward:
            return 0
        case .centered:
            return -sagitta * 0.5
        }
    }

    /// Local position in metres of one picture point on the curved plane, used
    /// by overlays such as the local cursor and confirmation card.
    static func surfacePoint(u: Float, v: Float, geometry: Geometry) -> SIMD3<Float> {
        let width = max(geometry.physicalWidth, 0.01)
        let height = width * max(geometry.aspect, 0.001)
        let x = (u - 0.5) * width
        let y = (0.5 - v) * height
        let m = metrics(for: geometry)
        guard m.arcAngle > 0.001 else {
            return SIMD3(x, y, 0)
        }
        let theta = (u - 0.5) * m.arcAngle
        let offsetZ = zOffset(placement: geometry.depthPlacement, sagitta: m.sagitta)
        return SIMD3(
            m.radius * sin(theta),
            y,
            m.radius * (1 - cos(theta)) + offsetZ
        )
    }

    /// Exact cylindrical inverse projection: converts a 3D hit point in the
    /// screen entity's local metre space back to normalised texture UV `[0, 1]²`.
    static func normalizedUV(fromMeshPosition position: SIMD3<Float>, geometry: Geometry) -> SIMD2<Float> {
        let width = max(geometry.physicalWidth, 0.01)
        let height = width * max(geometry.aspect, 0.001)
        let m = metrics(for: geometry)
        let u: Float
        if m.arcAngle > 0.001 {
            let offsetZ = zOffset(placement: geometry.depthPlacement, sagitta: m.sagitta)
            let radialZ = max(m.radius - (position.z - offsetZ), 1e-4)
            let theta = atan2(position.x, radialZ)
            u = (theta / m.arcAngle) + 0.5
        } else {
            u = (position.x / width) + 0.5
        }
        let v = 0.5 - (position.y / height)
        return SIMD2(min(max(u, 0), 1), min(max(v, 0), 1))
    }

    /// Converts a SwiftUI local `Point3D` (Y-down, origin top-left) on the
    /// fitted video rect to normalised `[0, 1]²` screen coordinates.
    static func normalizedUV(
        fromLocalPoint3D point: Point3D,
        viewSize: CGSize,
        geometry: Geometry
    ) -> SIMD2<Float> {
        let metersPerPoint = geometry.physicalWidth / max(Float(viewSize.width), 1)
        let meshPos = SIMD3<Float>(
            Float(point.x - viewSize.width * 0.5) * metersPerPoint,
            -Float(point.y - viewSize.height * 0.5) * metersPerPoint,
            Float(point.z) * metersPerPoint
        )
        return normalizedUV(fromMeshPosition: meshPos, geometry: geometry)
    }

    /// UInt16 triangle indices for the coarse physics collider grid, matching
    /// `ShapeResource.generateStaticMesh(positions:faceIndices:)`.
    static func makeCollisionIndicesUInt16() -> [UInt16] {
        var indices = [UInt16]()
        indices.reserveCapacity(colliderColumns * colliderRows * 6)
        let stride = UInt16(colliderColumns + 1)
        for row in 0..<colliderRows {
            for column in 0..<colliderColumns {
                let topLeft = UInt16(row) * stride + UInt16(column)
                let topRight = topLeft + 1
                let bottomLeft = topLeft + stride
                let bottomRight = bottomLeft + 1
                indices.append(contentsOf: [
                    topLeft, bottomLeft, bottomRight,
                    topLeft, bottomRight, topRight
                ])
            }
        }
        return indices
    }

    /// Coalesces off-main-thread physics mesh cooking so continuous 90 Hz
    /// curvature animation never floods RealityKit with redundant cooks.
    @MainActor
    final class ColliderCooker {
        private var pendingGeometry: Geometry?
        private var lastCookedGeometry: Geometry?
        private var cookTask: Task<Void, Never>?
        private(set) var latestShape: ShapeResource?

        func scheduleCook(
            for geometry: Geometry,
            debounceNanoseconds: UInt64 = 100_000_000,
            onReady: @escaping @MainActor (ShapeResource) -> Void
        ) {
            pendingGeometry = geometry
            guard cookTask == nil else { return }
            cookTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.cookTask = nil }
                while let target = self.pendingGeometry, target != self.lastCookedGeometry {
                    if self.lastCookedGeometry != nil, debounceNanoseconds > 0 {
                        try? await Task.sleep(nanoseconds: debounceNanoseconds)
                        if Task.isCancelled { break }
                    }
                    guard let snapshot = self.pendingGeometry, snapshot != self.lastCookedGeometry else {
                        continue
                    }
                    var positions = [SIMD3<Float>]()
                    positions.reserveCapacity((colliderColumns + 1) * (colliderRows + 1))
                    StreamVideoPlaneMesh.forEachVertex(
                        snapshot,
                        columns: colliderColumns,
                        rows: colliderRows,
                        cosineSpacing: false
                    ) { vertex in
                        positions.append(vertex.position)
                    }
                    let indices = StreamVideoPlaneMesh.makeCollisionIndicesUInt16()
                    do {
                        let shape = try await ShapeResource.generateStaticMesh(
                            positions: positions,
                            faceIndices: indices
                        )
                        if Task.isCancelled { break }
                        self.lastCookedGeometry = snapshot
                        self.latestShape = shape
                        onReady(shape)
                    } catch {
                        NSLog("[Video] Failed to cook curved collision mesh: %@", error.localizedDescription)
                        break
                    }
                }
            }
        }

        func cancel() {
            cookTask?.cancel()
            cookTask = nil
        }
    }

    /// Interleaved vertex layout shared by the MeshDescriptor fallback and the
    /// LowLevelMesh path: position @0, normal @16, uv @32, stride 48.
    struct PlaneVertex {
        var position: SIMD3<Float>
        var normal: SIMD3<Float>
        var uv: SIMD2<Float>

        static func validateLayout() {
            assert(MemoryLayout<PlaneVertex>.offset(of: \.position) == 0)
            assert(MemoryLayout<PlaneVertex>.offset(of: \.normal) == 16)
            assert(MemoryLayout<PlaneVertex>.offset(of: \.uv) == 32)
            assert(MemoryLayout<PlaneVertex>.stride == 48)
        }
    }

    /// The topology and the MeshResource are
    /// built once; curvature and window changes only rewrite buffer 0.
    @MainActor
    final class Host {
        let mesh: LowLevelMesh
        let resource: MeshResource
        private(set) var geometry: Geometry

        init(geometry: Geometry) throws {
            PlaneVertex.validateLayout()
            let vertexCount = (columns + 1) * (rows + 1)
            let descriptor = LowLevelMesh.Descriptor(
                vertexCapacity: vertexCount,
                vertexAttributes: [
                    .init(semantic: .position, format: .float3, layoutIndex: 0, offset: 0),
                    .init(semantic: .normal, format: .float3, layoutIndex: 0, offset: 16),
                    .init(semantic: .uv0, format: .float2, layoutIndex: 0, offset: 32)
                ],
                vertexLayouts: [
                    .init(bufferIndex: 0, bufferStride: MemoryLayout<PlaneVertex>.stride)
                ],
                indexCapacity: columns * rows * 6,
                indexType: .uint32
            )
            let mesh = try LowLevelMesh(descriptor: descriptor)
            let indices = StreamVideoPlaneMesh.makeTopologyIndices()
            mesh.replaceUnsafeMutableIndices { destination in
                indices.withUnsafeBytes { source in
                    guard let sourceAddress = source.baseAddress else { return }
                    destination.baseAddress?.copyMemory(
                        from: sourceAddress,
                        byteCount: min(source.count, destination.count)
                    )
                }
            }
            // Write the first cook before creating the MeshResource: the
            // resource snapshots the current buffer, so an empty vertex buffer
            // would make the whole plane invisible.
            let bounds = Self.writeVertices(mesh, geometry)
            Self.setPart(on: mesh, bounds: bounds)
            self.mesh = mesh
            self.geometry = geometry
            self.resource = try MeshResource(from: mesh)
        }

        /// Rewrites the vertex buffer in place when the shape actually changed.
        @discardableResult
        func update(_ geometry: Geometry) -> Bool {
            guard geometry != self.geometry else { return false }
            self.geometry = geometry
            let bounds = Self.writeVertices(mesh, geometry)
            Self.setPart(on: mesh, bounds: bounds)
            return true
        }

        private static func setPart(on mesh: LowLevelMesh, bounds: BoundingBox) {
            mesh.parts.replaceAll([
                .init(
                    indexOffset: 0,
                    indexCount: StreamVideoPlaneMesh.columns * StreamVideoPlaneMesh.rows * 6,
                    topology: .triangle,
                    materialIndex: 0,
                    bounds: bounds
                )
            ])
        }

        private static func writeVertices(
            _ mesh: LowLevelMesh,
            _ geometry: Geometry
        ) -> BoundingBox {
            var boundsMin = SIMD3<Float>(repeating: .infinity)
            var boundsMax = SIMD3<Float>(repeating: -.infinity)
            mesh.withUnsafeMutableBytes(bufferIndex: 0) { destination in
                guard let base = destination.baseAddress else { return }
                let vertices = base.assumingMemoryBound(to: PlaneVertex.self)
                var index = 0
                StreamVideoPlaneMesh.forEachVertex(geometry) { vertex in
                    vertices[index] = vertex
                    boundsMin = simd_min(boundsMin, vertex.position)
                    boundsMax = simd_max(boundsMax, vertex.position)
                    index += 1
                }
            }
            return BoundingBox(min: boundsMin, max: boundsMax)
        }
    }

    static func makeTopologyIndices() -> [UInt32] {
        var indices = [UInt32]()
        indices.reserveCapacity(columns * rows * 6)
        let stride = UInt32(columns + 1)
        for row in 0..<rows {
            for column in 0..<columns {
                let topLeft = UInt32(row) * stride + UInt32(column)
                let topRight = topLeft + 1
                let bottomLeft = topLeft + stride
                let bottomRight = bottomLeft + 1
                indices.append(contentsOf: [
                    topLeft, bottomLeft, bottomRight,
                    topLeft, bottomRight, topRight
                ])
            }
        }
        return indices
    }

    private static func gridSample(index: Int, count: Int, cosineSpacing: Bool) -> Float {
        let linear = Float(index) / Float(count)
        guard cosineSpacing else { return linear }
        // Clusters vertices smoothly near all four edges/corners while keeping even midpoints exact.
        return 0.5 * (1 - cos(.pi * linear))
    }

    /// Walks the render grid once in real meters, applying the rounded-corner
    /// clamp and then bending each vertex onto the cylinder arc.
    static func forEachVertex(_ geometry: Geometry, _ body: (PlaneVertex) -> Void) {
        forEachVertex(
            geometry,
            columns: columns,
            rows: rows,
            cosineSpacing: true,
            body
        )
    }

    static func forEachVertex(
        _ geometry: Geometry,
        columns: Int,
        rows: Int,
        cosineSpacing: Bool,
        _ body: (PlaneVertex) -> Void
    ) {
        let width = max(geometry.physicalWidth, 0.01)
        let height = width * max(geometry.aspect, 0.001)
        let cornerRadius = min(max(geometry.cornerRadiusFraction, 0), 1) * width
        let m = metrics(for: geometry)
        let curved = m.arcAngle > 0.001
        let radius = m.radius
        let offsetZ = zOffset(placement: geometry.depthPlacement, sagitta: m.sagitta)

        var uValues = [Float](repeating: 0, count: columns + 1)
        for column in 0...columns {
            uValues[column] = gridSample(index: column, count: columns, cosineSpacing: cosineSpacing)
        }
        var vValues = [Float](repeating: 0, count: rows + 1)
        for row in 0...rows {
            vValues[row] = gridSample(index: row, count: rows, cosineSpacing: cosineSpacing)
        }

        var columnX = [Float](repeating: 0, count: columns + 1)
        var columnZ = columnX
        var columnNormalX = columnX
        var columnNormalZ = columnX
        if curved {
            for column in 0...columns {
                let theta = (uValues[column] - 0.5) * m.arcAngle
                columnX[column] = radius * sin(theta)
                columnZ[column] = radius * (1 - cos(theta)) + offsetZ
                columnNormalX[column] = -sin(theta)
                columnNormalZ[column] = cos(theta)
            }
        }

        let uvInset: Float = 0.0005
        let halfWidth = width * 0.5
        let halfHeight = height * 0.5
        let cornerX = halfWidth - cornerRadius
        let cornerY = halfHeight - cornerRadius
        // A straight-edge vertex is exactly one radius from the corner centre;
        // without this tolerance Float rounding can treat it as outside and
        // collapse the outer row onto the corner (a smeared border).
        let cornerTolerance = width * 1e-5

        for row in 0...rows {
            let v = vValues[row]
            let y = (0.5 - v) * height
            for column in 0...columns {
                let u = uValues[column]
                var x = (u - 0.5) * width
                var py = y
                var movedX = false
                var uFinal = u
                var vFinal = v

                if cornerRadius > 0 {
                    let sx = abs(x) - cornerX
                    let sy = abs(py) - cornerY
                    if sx > 0 || sy > 0 {
                        let dx = max(sx, 0)
                        let dy = max(sy, 0)
                        let length = simd_length(SIMD2<Float>(dx, dy))
                        if length > cornerRadius + cornerTolerance {
                            let signX: Float = (x >= 0) ? 1 : -1
                            let signY: Float = (py >= 0) ? 1 : -1
                            let clampedX = signX * (cornerX + dx / length * cornerRadius)
                            let clampedY = signY * (cornerY + dy / length * cornerRadius)
                            movedX = clampedX != x
                            x = clampedX
                            py = clampedY
                            uFinal = x / width + 0.5
                            vFinal = 0.5 - py / height
                        }
                    }
                }

                let uTex = uFinal * (1 - 2 * uvInset) + uvInset
                let vTex = (1 - vFinal) * (1 - 2 * uvInset) + uvInset
                let position: SIMD3<Float>
                let normal: SIMD3<Float>
                if curved {
                    if movedX {
                        let theta = (x / width) * m.arcAngle
                        position = SIMD3(
                            radius * sin(theta),
                            py,
                            radius * (1 - cos(theta)) + offsetZ
                        )
                        normal = SIMD3(-sin(theta), 0, cos(theta))
                    } else {
                        position = SIMD3(columnX[column], py, columnZ[column])
                        normal = SIMD3(columnNormalX[column], 0, columnNormalZ[column])
                    }
                } else {
                    position = SIMD3(x, py, 0)
                    normal = SIMD3(0, 0, 1)
                }
                body(PlaneVertex(position: position, normal: normal, uv: SIMD2(uTex, vTex)))
            }
        }
    }

    /// Fallback used only if LowLevelMesh allocation fails.
    static func makeMesh(_ geometry: Geometry) throws -> MeshResource {
        let count = (columns + 1) * (rows + 1)
        var positions = [SIMD3<Float>]()
        var normals = [SIMD3<Float>]()
        var uvs = [SIMD2<Float>]()
        positions.reserveCapacity(count)
        normals.reserveCapacity(count)
        uvs.reserveCapacity(count)
        forEachVertex(geometry) { vertex in
            positions.append(vertex.position)
            normals.append(vertex.normal)
            uvs.append(vertex.uv)
        }

        var descriptor = MeshDescriptor(name: "curved_video_plane")
        descriptor.positions = MeshBuffers.Positions(positions)
        descriptor.normals = MeshBuffers.Normals(normals)
        descriptor.textureCoordinates = MeshBuffers.TextureCoordinates(uvs)
        descriptor.primitives = .triangles(makeTopologyIndices())
        return try MeshResource.generate(from: [descriptor])
    }
}

/// The window picture is video, not scene content: RealityKit's post-process
/// tone map would raise brightness, contrast and saturation relative to the
/// system video layer. The plane's unlit material opts out so the decoder's
/// colors reach the compositor unchanged.
@MainActor
enum StreamVideoMaterialFactory {
    static func unlit(texture: TextureResource) -> UnlitMaterial {
        var material = UnlitMaterial(applyPostProcessToneMap: false)
        material.color.texture = UnlitMaterial.Texture(texture)
        // The curved plane's winding is authored for its +z face. Render both
        // sides so a LowLevelMesh index order can never cull the picture.
        material.faceCulling = .none
        return material
    }
}

/// Animates inverse cylinder curvature (`1 / radius`) smoothly across Flat <-> Curved transitions.
struct AnimatedCurvatureModifier: ViewModifier, Animatable {
    var inverseRadius: Float
    let onStep: @MainActor (Float) -> Void

    nonisolated var animatableData: Float {
        get { inverseRadius }
        set { inverseRadius = newValue }
    }

    func body(content: Content) -> some View {
        content.onChange(of: inverseRadius, initial: true) { _, newValue in
            onStep(newValue)
        }
    }
}

/// Holds the scene handles and the last applied transforms. RealityKit
/// delivers scene updates on the main thread, so the box needs no lock.
@MainActor
final class StreamVideoSurfaceRuntime {
    weak var screen: ModelEntity?
    var ruler: Entity?
    var confirmCard: Entity?
    /// Metres in front of the picture plane. Small enough that the card reads
    /// as painted on the screen rather than hovering; the local cursor uses a
    /// similar offset for the same reason.
    static let confirmCardDepth: Float = 0.012
    var planeGeometry: StreamVideoPlaneMesh.Geometry?
    var planeHost: StreamVideoPlaneMesh.Host?
    var localCursor: Entity?
    private var lastCursorPosition = CGPoint(x: -1, y: -1)
    private var lastCursorVisible = false
    private var lastCursorScale: Float = 0

    private var lastUpdateSize: CGSize = .zero
    private var appliedMode: VideoMode?
    private var appliedSBSPresentation: Bool?
    private var appliedTexture: ObjectIdentifier?
    private var desiredAspect: Float = 0
    private var desiredMode: VideoMode = .standard2D
    /// Whether the SBS material should be bound, which is not the same as the
    /// mode: "SBS Only" shows a mono frame as two halves.
    private var desiredSBSPresentation = false
    private var desiredShowConfirmCard = false
    private var currentTexture: TextureResource?
    /// Last drawable queue the decoder delivered. Kept so a texture swap can
    /// re-attach it instead of leaving the new resource empty.
    private var lastDrawableQueue: TextureResource.DrawableQueue?
    private var lastCardScale: Float = 0
    /// Physical width of the picture in metres, refreshed on every scene
    /// update. The confirmation card sizes itself from this so it keeps its
    /// proportion to the window instead of staying a fixed size.
    private var screenPhysicalWidth: Float = 1.4
    private let colliderCooker = StreamVideoPlaneMesh.ColliderCooker()
    private var currentCollisionShape: ShapeResource?
    private var collisionEnabled = false

    /// Refreshes the values the per-frame closure reads. The subscription is
    /// created once, so it must not capture presentation state.
    func configure(
        screenAspect: Float,
        videoMode: VideoMode,
        sbsPresentation: Bool,
        showConfirmCard: Bool,
        texture: TextureResource
    ) {
        desiredAspect = screenAspect
        desiredMode = videoMode
        desiredSBSPresentation = sbsPresentation
        desiredShowConfirmCard = showConfirmCard
        if currentTexture !== texture {
            currentTexture = texture
            // Toggling 3D or changing resolution replaces the texture resource
            // that carried the drawables. Re-attach the last delivered queue,
            // otherwise the new resource keeps whatever the old one was
            // showing (a stale double-width picture, or nothing at all).
            if let lastDrawableQueue {
                texture.replace(withDrawables: lastDrawableQueue)
            }
        }
    }

    /// Binds a freshly delivered drawable queue to the current texture. The
    /// texture changes when a live 3D toggle resizes the SBS output.
    func bind(_ queue: TextureResource.DrawableQueue) {
        lastDrawableQueue = queue
        currentTexture?.replace(withDrawables: queue)
    }

    func updateScene(
        size: CGSize,
        physicalWidth measuredWidth: Float,
        screenAspect: Float,
        cornerRadius: Float,
        curvature: Float,
        inverseRadiusOverride: Float? = nil,
        depthPlacement: StreamVideoPlaneMesh.DepthPlacement,
        cursorPosition: CGPoint,
        cursorVisible: Bool,
        showConfirmCard: Bool,
        attachments: RealityViewAttachments
    ) {
        desiredAspect = screenAspect
        desiredShowConfirmCard = showConfirmCard

        // Attachments can become available after the make closure ran; adopt
        // the card lazily so the dialog can never stay orphaned.
        if confirmCard == nil, let card = attachments.entity(for: "sbsConfirm") {
            screen?.addChild(card)
            confirmCard = card
        }

        guard size.width > 10, size.height > 10 else { return }

        // Keep ModelEntity at 1:1 physical scale so curved Z-depth is never
        // crushed by non-uniform Z scaling. Use GeometryReader3D extents first,
        // falling back to the invisible 100pt calibration ruler if needed.
        var metersPerPoint: Float = 0
        if let ruler = self.ruler {
            let rulerWidth = ruler.visualBounds(relativeTo: nil).extents.x
            if rulerWidth > 0 {
                metersPerPoint = rulerWidth / 100
            }
        }
        var physicalWidth = measuredWidth
        if physicalWidth <= 0.01, metersPerPoint > 0 {
            physicalWidth = Float(size.width) * metersPerPoint
        }
        if physicalWidth <= 0.01 {
            physicalWidth = screenPhysicalWidth > 0.01 ? screenPhysicalWidth : 1.4
        }
        if let screen, screen.scale != .one {
            screen.scale = .one
        }
        screenPhysicalWidth = physicalWidth

        let geometryChanged = applyPlaneGeometry(
            StreamVideoPlaneMesh.Geometry(
                aspect: screenAspect,
                cornerRadiusFraction: cornerRadius,
                curvatureFraction: curvature,
                physicalWidth: physicalWidth,
                depthPlacement: depthPlacement,
                inverseRadiusOverride: inverseRadiusOverride
            )
        )
        let sizeChanged =
            abs(size.width - lastUpdateSize.width) >= 1.0 ||
            abs(size.height - lastUpdateSize.height) >= 1.0
        let cursorChanged =
            cursorVisible != lastCursorVisible ||
            abs(cursorPosition.x - lastCursorPosition.x) > 0.0005 ||
            abs(cursorPosition.y - lastCursorPosition.y) > 0.0005
        guard geometryChanged || sizeChanged || cursorChanged || lastUpdateSize == .zero else { return }
        lastUpdateSize = size
        lastCursorVisible = cursorVisible
        lastCursorPosition = cursorPosition

        if let cursor = localCursor {
            cursor.isEnabled = cursorVisible
            if cursorVisible, let geometry = planeGeometry {
                let point = StreamVideoPlaneMesh.surfacePoint(
                    u: Float(cursorPosition.x),
                    v: Float(cursorPosition.y),
                    geometry: geometry
                )
                cursor.position = [point.x, point.y, point.z + 0.012]
                let resolvedMetersPerPoint = metersPerPoint > 0
                    ? metersPerPoint
                    : physicalWidth / max(Float(size.width), 1)
                if resolvedMetersPerPoint > 0 {
                    let bounds = cursor.visualBounds(relativeTo: nil)
                    if bounds.extents.x > 0 {
                        let unscaled = bounds.extents.x / max(cursor.scale.x, 0.0001)
                        let scale = 22 * resolvedMetersPerPoint / unscaled
                        if abs(scale - lastCursorScale) > 0.0005 {
                            cursor.scale = [scale, scale, scale]
                            lastCursorScale = scale
                        }
                    }
                }
            }
        }

        updateConfirmCard()
    }

    func setInitialPhysicalWidth(_ width: Float) {
        if width > 0.01 {
            screenPhysicalWidth = width
        }
    }

    func updateCurvatureGeometry(
        screenAspect: Float,
        cornerRadius: Float,
        curvature: Float,
        inverseRadiusOverride: Float? = nil,
        depthPlacement: StreamVideoPlaneMesh.DepthPlacement
    ) {
        let physicalWidth = screenPhysicalWidth > 0.01 ? screenPhysicalWidth : 1.4
        let geometry = StreamVideoPlaneMesh.Geometry(
            aspect: screenAspect,
            cornerRadiusFraction: cornerRadius,
            curvatureFraction: curvature,
            physicalWidth: physicalWidth,
            depthPlacement: depthPlacement,
            inverseRadiusOverride: inverseRadiusOverride
        )
        if applyPlaneGeometry(geometry) {
            updateConfirmCard()
        }
    }

    func setCollisionEnabled(_ enabled: Bool) {
        guard collisionEnabled != enabled else { return }
        collisionEnabled = enabled
        if enabled {
            screen?.components.set(InputTargetComponent(allowedInputTypes: .all))
            if let geometry = planeGeometry {
                scheduleColliderCook(for: geometry)
            }
        } else {
            colliderCooker.cancel()
            currentCollisionShape = nil
            screen?.components.set(CollisionComponent(shapes: []))
            screen?.components.remove(InputTargetComponent.self)
        }
    }

    @discardableResult
    private func applyPlaneGeometry(_ geometry: StreamVideoPlaneMesh.Geometry) -> Bool {
        guard geometry != planeGeometry else { return false }
        planeGeometry = geometry
        if let host = planeHost {
            _ = host.update(geometry)
        } else if let screen,
                  let mesh = try? StreamVideoPlaneMesh.makeMesh(geometry) {
            // Fallback path only: LowLevelMesh allocation failed.
            let materials = screen.model?.materials ?? []
            screen.components.set(ModelComponent(mesh: mesh, materials: materials))
        }
        if collisionEnabled {
            scheduleColliderCook(for: geometry)
        } else {
            currentCollisionShape = nil
        }
        return true
    }

    private func scheduleColliderCook(for geometry: StreamVideoPlaneMesh.Geometry) {
        colliderCooker.scheduleCook(for: geometry) { [weak self] shape in
            guard let self else { return }
            self.currentCollisionShape = shape
            if self.collisionEnabled {
                self.screen?.components.set(CollisionComponent(shapes: [shape]))
                NSLog("[Video] Curved collision mesh updated")
            }
        }
    }

    func updateScreenMaterial(
        videoMode: VideoMode,
        sbsPresentation: Bool,
        material: ShaderGraphMaterial?,
        texture: TextureResource
    ) {
        desiredMode = videoMode
        desiredSBSPresentation = sbsPresentation
        let textureID = ObjectIdentifier(texture)
        guard let screen,
              appliedMode != videoMode
                || appliedSBSPresentation != sbsPresentation
                || appliedTexture != textureID else { return }

        if sbsPresentation, var material {
            do {
                try material.setParameter(name: "texture", value: .textureResource(texture))
                screen.model?.materials = [material]
                appliedMode = .sideBySide3D
                appliedSBSPresentation = true
                appliedTexture = textureID
            } catch {
                NSLog("[Video] Failed to set SBS texture parameter: %@", "\(error)")
                screen.model?.materials = [StreamVideoMaterialFactory.unlit(texture: texture)]
                appliedMode = .standard2D
                appliedSBSPresentation = false
                appliedTexture = textureID
            }
        } else {
            screen.model?.materials = [StreamVideoMaterialFactory.unlit(texture: texture)]
            appliedMode = .standard2D
            appliedSBSPresentation = false
            appliedTexture = textureID
        }
    }

    func updateConfirmCard() {
        guard let confirmCard else { return }
        // Called on every scene tick. Writing the same value still marks the
        // entity dirty, so only touch it when the state actually changed.
        if confirmCard.isEnabled != desiredShowConfirmCard {
            confirmCard.isEnabled = desiredShowConfirmCard
        }
        guard desiredShowConfirmCard else { return }

        if let screen, confirmCard.parent !== screen {
            screen.addChild(confirmCard)
        }
        if let geometry = planeGeometry {
            let centerPoint = StreamVideoPlaneMesh.surfacePoint(u: 0.5, v: 0.5, geometry: geometry)
            // Keep the 3D confirmation card on the flat window/toolbar plane (z = 0)
            // rather than recessing into a curved screen's concave center where its
            // left/right edges can clip behind the curved mesh.
            let cardZ = max(0, centerPoint.z) + Self.confirmCardDepth
            let desiredPosition = SIMD3<Float>(0, 0, cardZ)
            if simd_distance(confirmCard.position, desiredPosition) > 0.0005 {
                confirmCard.position = desiredPosition
            }
        } else if confirmCard.position.z != Self.confirmCardDepth {
            confirmCard.position = [0, 0, Self.confirmCardDepth]
        }

        let bounds = confirmCard.visualBounds(relativeTo: nil)
        guard bounds.extents.x > 0 else { return }
        let unscaledWidth = Float(bounds.extents.x) / max(confirmCard.scale.x, 0.0001)
        guard unscaledWidth > 0 else { return }
        // Size the card relative to the picture, so a small window still gets a
        // legible card and a large one does not get an oversized panel. The
        // card holds four buttons and a paragraph, so it needs a meaningful
        // share of the width: at half the picture, the body text lands around
        // 26 mm tall, readable at normal viewing distance.
        let target = min(max(screenPhysicalWidth * 0.50, 0.45), 0.95)
        let scale = target / unscaledWidth
        guard abs(scale - lastCardScale) > 0.0001 else { return }
        confirmCard.scale = [scale, scale, scale]
        lastCardScale = scale
    }

}

/// Asks how to enter side-by-side 3D. The card sits on the picture itself, not
/// floating in front of it, so it reads as an on-screen overlay.
struct SBSConfirmCard: View {
    let localConversion: Bool
    let onEnable: () -> Void
    let onSBSOnly: () -> Void
    let onShowSettings: () -> Void
    let onCancel: () -> Void

    private var title: LocalizedStringKey {
        localConversion ? "Enable Real-time 3D" : "Enable SBS 3D"
    }

    private var detail: LocalizedStringKey {
        localConversion
            ? "Convert this 2D stream to 3D on this device using the Neural Engine."
            : "Use software such as ReShade + Depth3D on your host PC to utilize SBS mode."
    }

    private var actionTitle: LocalizedStringKey {
        localConversion ? "Enable 3D" : "Enable SBS 3D"
    }

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "view.3d")
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(.white)

            VStack(spacing: 8) {
                Text(title)
                    .font(.title3.bold())
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 12) {
                Button(action: onEnable) {
                    Text(actionTitle)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                Button("Settings", action: onShowSettings)
                    .buttonStyle(.bordered)

                if localConversion {
                    // Skip the on-device conversion and treat the host frame as
                    // already packed, which is what ReShade + Depth3D produces.
                    Button("SBS Only", action: onSBSOnly)
                        .buttonStyle(.bordered)
                }

                Button("Cancel", action: onCancel)
                    .buttonStyle(.bordered)
            }
        }
        .padding(24)
        .frame(width: 520)
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// The local cursor drawn as a RealityKit attachment so it renders in front of
/// the video plane (the window's 2D layer sits behind scene content).
private struct LocalCursorView: View {
    var body: some View {
        Image(systemName: "cursorarrow")
            .font(.system(size: 22, weight: .semibold))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.9), radius: 1.5)
            .frame(width: 28, height: 28)
    }
}


/// Diagnostic only: records when the stream window's RealityKit scene last ran
/// its update. A frozen window stops ticking while the rest of the app keeps
/// running, so a gap here says the scene died rather than the main thread.
final class SceneTickMonitor: @unchecked Sendable {
    static let shared = SceneTickMonitor()

    private let lock = NSLock()
    private var lastTick = CFAbsoluteTimeGetCurrent()
    private var started = false
    private var reportedStall = false

    func tick() {
        lock.lock()
        lastTick = CFAbsoluteTimeGetCurrent()
        reportedStall = false
        let needsTimer = !started
        started = true
        lock.unlock()
        if needsTimer { startTimer() }
    }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "com.moonlightvision.scene-tick", qos: .utility)
        )
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let age = CFAbsoluteTimeGetCurrent() - self.lastTick
            let alreadyReported = self.reportedStall
            if age > 2.5, !alreadyReported { self.reportedStall = true }
            self.lock.unlock()
            if age > 2.5, !alreadyReported {
                NSLog("[Stream] scene update stalled for %.1fs — the window scene is not ticking", age)
            }
        }
        timer.resume()
    }
}

/// UIHostingController subclass that hides the visionOS container glass background
/// while keeping an independent full-screen modal depth budget (matching SDL3).
private final class ClearCurvedHostingController<Content: View>: UIHostingController<Content> {
    override var preferredContainerBackgroundStyle: UIContainerBackgroundStyle {
        .hidden
    }
}

/// Presents SwiftUI / RealityKit curved-screen content using SDL3's two-phase
/// `.fullScreen` modal `UIHostingController` pattern so deep curves get an
/// independent visionOS depth budget instead of being clipped by the window,
/// while attaching window ornaments directly via `UIHostingOrnament`.
struct CurvedModalPresentationHost<Content: View, TopOrnament: View, BottomOrnament: View>: UIViewControllerRepresentable {
    let waitForContentReady: Bool
    let onPresentationChange: (@MainActor (Bool) -> Void)?
    let onDismantle: (@MainActor () -> Void)?
    private let hasTopOrnament: Bool
    private let hasBottomOrnament: Bool
    private let topOrnament: () -> TopOrnament
    private let bottomOrnament: () -> BottomOrnament
    private let content: (_ onContentReady: @escaping @MainActor () -> Void) -> Content

    init(
        waitForContentReady: Bool = true,
        onPresentationChange: (@MainActor (Bool) -> Void)? = nil,
        onDismantle: (@MainActor () -> Void)? = nil,
        @ViewBuilder topOrnament: @escaping () -> TopOrnament,
        @ViewBuilder bottomOrnament: @escaping () -> BottomOrnament,
        @ViewBuilder content: @escaping (_ onContentReady: @escaping @MainActor () -> Void) -> Content
    ) {
        self.waitForContentReady = waitForContentReady
        self.onPresentationChange = onPresentationChange
        self.onDismantle = onDismantle
        self.hasTopOrnament = TopOrnament.self != EmptyView.self
        self.hasBottomOrnament = BottomOrnament.self != EmptyView.self
        self.topOrnament = topOrnament
        self.bottomOrnament = bottomOrnament
        self.content = content
    }

    init(
        waitForContentReady: Bool = true,
        onPresentationChange: (@MainActor (Bool) -> Void)? = nil,
        onDismantle: (@MainActor () -> Void)? = nil,
        @ViewBuilder content: @escaping (_ onContentReady: @escaping @MainActor () -> Void) -> Content
    ) where TopOrnament == EmptyView, BottomOrnament == EmptyView {
        self.init(
            waitForContentReady: waitForContentReady,
            onPresentationChange: onPresentationChange,
            onDismantle: onDismantle,
            topOrnament: { EmptyView() },
            bottomOrnament: { EmptyView() },
            content: content
        )
    }

    init(
        waitForContentReady: Bool = true,
        onPresentationChange: (@MainActor (Bool) -> Void)? = nil,
        onDismantle: (@MainActor () -> Void)? = nil,
        @ViewBuilder bottomOrnament: @escaping () -> BottomOrnament,
        @ViewBuilder content: @escaping (_ onContentReady: @escaping @MainActor () -> Void) -> Content
    ) where TopOrnament == EmptyView {
        self.init(
            waitForContentReady: waitForContentReady,
            onPresentationChange: onPresentationChange,
            onDismantle: onDismantle,
            topOrnament: { EmptyView() },
            bottomOrnament: bottomOrnament,
            content: content
        )
    }

    @MainActor
    func makeUIViewController(context: Context) -> CurvedModalAnchorViewController<Content, TopOrnament, BottomOrnament> {
        CurvedModalAnchorViewController(
            waitForContentReady: waitForContentReady,
            onPresentationChange: onPresentationChange,
            onDismantle: onDismantle,
            hasTopOrnament: hasTopOrnament,
            hasBottomOrnament: hasBottomOrnament,
            topOrnamentBuilder: topOrnament,
            bottomOrnamentBuilder: bottomOrnament,
            contentBuilder: content
        )
    }

    @MainActor
    func updateUIViewController(
        _ uiViewController: CurvedModalAnchorViewController<Content, TopOrnament, BottomOrnament>,
        context: Context
    ) {
        uiViewController.update(
            onPresentationChange: onPresentationChange,
            onDismantle: onDismantle,
            topOrnamentBuilder: topOrnament,
            bottomOrnamentBuilder: bottomOrnament,
            contentBuilder: content
        )
    }

    @MainActor
    static func dismantleUIViewController(
        _ uiViewController: CurvedModalAnchorViewController<Content, TopOrnament, BottomOrnament>,
        coordinator: ()
    ) {
        uiViewController.teardown()
    }
}

@MainActor
final class CurvedModalAnchorViewController<Content: View, TopOrnament: View, BottomOrnament: View>: UIViewController {
    private let waitForContentReady: Bool
    private var onPresentationChange: (@MainActor (Bool) -> Void)?
    private var onDismantle: (@MainActor () -> Void)?
    private let hasTopOrnament: Bool
    private let hasBottomOrnament: Bool
    private var topOrnamentBuilder: () -> TopOrnament
    private var bottomOrnamentBuilder: () -> BottomOrnament
    private var contentBuilder: (_ onContentReady: @escaping @MainActor () -> Void) -> Content
    private var hostingController: ClearCurvedHostingController<Content>?
    private var hasAppeared = false
    private var isContentReady = false
    private var isPresentedModally = false
    private var isPresentingOrPresented = false

    override var preferredContainerBackgroundStyle: UIContainerBackgroundStyle {
        .hidden
    }

    init(
        waitForContentReady: Bool,
        onPresentationChange: (@MainActor (Bool) -> Void)?,
        onDismantle: (@MainActor () -> Void)?,
        hasTopOrnament: Bool,
        hasBottomOrnament: Bool,
        topOrnamentBuilder: @escaping () -> TopOrnament,
        bottomOrnamentBuilder: @escaping () -> BottomOrnament,
        contentBuilder: @escaping (_ onContentReady: @escaping @MainActor () -> Void) -> Content
    ) {
        self.waitForContentReady = waitForContentReady
        self.onPresentationChange = onPresentationChange
        self.onDismantle = onDismantle
        self.hasTopOrnament = hasTopOrnament
        self.hasBottomOrnament = hasBottomOrnament
        self.topOrnamentBuilder = topOrnamentBuilder
        self.bottomOrnamentBuilder = bottomOrnamentBuilder
        self.contentBuilder = contentBuilder
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        let rootView = contentBuilder { [weak self] in
            self?.handleContentReady()
        }
        let hc = ClearCurvedHostingController(rootView: rootView)
        hc.modalPresentationStyle = .fullScreen
        hc.view.backgroundColor = .clear
        hostingController = hc

        if waitForContentReady {
            hc.view.layer.opacity = 0
            // Phase 1: bootstrap as a hidden child VC so RealityView loads and warms up.
            addChild(hc)
            hc.view.frame = view.bounds
            hc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(hc.view)
            hc.didMove(toParent: self)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
        presentIfReady()
    }

    func update(
        onPresentationChange: (@MainActor (Bool) -> Void)?,
        onDismantle: (@MainActor () -> Void)?,
        topOrnamentBuilder: @escaping () -> TopOrnament,
        bottomOrnamentBuilder: @escaping () -> BottomOrnament,
        contentBuilder: @escaping (_ onContentReady: @escaping @MainActor () -> Void) -> Content
    ) {
        self.onPresentationChange = onPresentationChange
        self.onDismantle = onDismantle
        self.topOrnamentBuilder = topOrnamentBuilder
        self.bottomOrnamentBuilder = bottomOrnamentBuilder
        self.contentBuilder = contentBuilder
        // Root view and ornaments observe @Observable state directly; do not
        // clobber rootView once hosted or SwiftUI will tear down/stall active sliders.
    }

    func teardown() {
        guard let hc = hostingController else { return }
        hc.ornaments = []
        if presentedViewController === hc || hc.presentingViewController != nil {
            hc.dismiss(animated: false)
        }
        if hc.parent === self {
            hc.willMove(toParent: nil)
            hc.view.removeFromSuperview()
            hc.removeFromParent()
        }
        hostingController = nil
        isPresentedModally = false
        isPresentingOrPresented = false
        onPresentationChange?(false)
        onDismantle?()
    }

    private func handleContentReady() {
        guard !isContentReady else { return }
        isContentReady = true
        presentIfReady()
    }

    private func presentIfReady() {
        guard hasAppeared,
              !isPresentedModally,
              !isPresentingOrPresented,
              !isBeingDismissed,
              presentedViewController == nil,
              view.window != nil,
              let hc = hostingController else { return }
        if waitForContentReady && !isContentReady { return }

        isPresentingOrPresented = true
        onPresentationChange?(true)

        // Phase 2: detach from parent (if attached) and present fullScreen modally to obtain
        // visionOS's independent modal depth budget.
        if hc.parent === self {
            hc.willMove(toParent: nil)
            hc.view.removeFromSuperview()
            hc.removeFromParent()
        }
        hc.view.layer.opacity = 1

        present(hc, animated: false) { [weak self] in
            guard let self, let hc = self.hostingController else { return }
            self.isPresentedModally = true

            var ornaments: [UIOrnament] = []
            if self.hasBottomOrnament {
                let bottomBuilder = self.bottomOrnamentBuilder
                ornaments.append(
                    UIHostingOrnament(
                        sceneAnchor: .bottom,
                        contentAlignment: Alignment(horizontal: .center, vertical: .controlBarTop)
                    ) {
                        bottomBuilder()
                    }
                )
            }
            if self.hasTopOrnament {
                let topBuilder = self.topOrnamentBuilder
                ornaments.append(
                    UIHostingOrnament(sceneAnchor: .top, contentAlignment: .bottom) {
                        topBuilder()
                    }
                )
            }
            hc.ornaments = ornaments
            NSLog(
                "[CurvedModal] Presented fullScreen modal hosting controller; Attached %d UIHostingOrnament(s)",
                ornaments.count
            )
        }
    }
}

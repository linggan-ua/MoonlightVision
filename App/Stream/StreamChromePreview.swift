//
//  StreamChromePreview.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

#if DEBUG
import CoreGraphics
import Observation
@preconcurrency import RealityKit
import SwiftUI
import UIKit
import simd

@Observable
@MainActor
private final class CurvedPreviewState {
    var curvaturePercent: Double
    var useModalPresentation: Bool
    var depthPlacement: StreamVideoPlaneMesh.DepthPlacement
    var dimSurroundings: Bool = false
    var physicalWidth: Float = 1.4
    var volume: Double = 0.72
    var showStats: Bool = false
    var showKeyboard: Bool = false
    var lastHitUV: SIMD2<Float>? = nil

    init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        if let idx = arguments.firstIndex(of: "-previewCurvature"),
           idx + 1 < arguments.count,
           let parsed = Double(arguments[idx + 1]) {
            self.curvaturePercent = min(max(parsed, 0), 100)
        } else {
            self.curvaturePercent = 100
        }
        self.useModalPresentation = !arguments.contains("-previewInline")
        if arguments.contains("-previewForward") {
            self.depthPlacement = .forward
        } else if arguments.contains("-previewCentered") {
            self.depthPlacement = .centered
        } else {
            self.depthPlacement = .recessed
        }
    }

    var curvatureFraction: Float {
        Float(curvaturePercent / 100.0)
    }

    var currentGeometry: StreamVideoPlaneMesh.Geometry {
        StreamVideoPlaneMesh.Geometry(
            aspect: 9.0 / 16.0,
            cornerRadiusFraction: 0.02,
            curvatureFraction: curvatureFraction,
            physicalWidth: physicalWidth,
            depthPlacement: depthPlacement
        )
    }

    var metricsSummary: String {
        let g = currentGeometry
        let m = StreamVideoPlaneMesh.metrics(for: g)
        let base: String
        if curvatureFraction > 0.001, m.arcAngle > 0.001 {
            let radiusMM = Int((m.radius * 1000).rounded())
            let arcDeg = Int((m.arcAngle * 180 / .pi).rounded())
            let sagittaCM = m.sagitta * 100
            base = String(format: "%dR · %d° · %.1f cm", radiusMM, arcDeg, sagittaCM)
        } else {
            base = String(format: "Flat · W %.2fm", physicalWidth)
        }
        if let uv = lastHitUV {
            return String(format: "%@ · UV %.2f,%.2f", base, uv.x, uv.y)
        }
        return base
    }
}

/// A DEBUG-only rendering of the stream chrome and real curved `LowLevelMesh`,
/// launched with `-streamPreview` or from Settings -> Open Curved Screen Preview.
struct StreamChromePreview: View {
    @State private var state = CurvedPreviewState()
    @State private var texture: TextureResource?

    var body: some View {
        Group {
            if let texture {
                if state.useModalPresentation {
                    CurvedModalPresentationHost(
                        waitForContentReady: true,
                        bottomOrnament: {
                            CurvedPreviewBottomOrnament(state: state)
                        }
                    ) { onReady in
                        CurvedPreviewStageView(
                            state: state,
                            texture: texture,
                            onContentReady: onReady
                        )
                    }
                } else {
                    CurvedPreviewStageView(
                        state: state,
                        texture: texture,
                        onContentReady: nil
                    )
                    .ornament(attachmentAnchor: .scene(.bottom), contentAlignment: .top) {
                        CurvedPreviewBottomOrnament(state: state)
                    }
                }
            } else {
                ProgressView("Preparing Curved Screen Preview…")
                    .task {
                        texture = Self.makeGridTestTexture()
                    }
            }
        }
        .glassBackgroundEffect(displayMode: .never)
    }

    private static func makeGridTestTexture() -> TextureResource? {
        let width = 1920
        let height = 1080
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        // Flip to top-left origin for UIKit text/drawing convenience.
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)

        // Deep slate gradient background so curved shading and contrast pop.
        let bgColors = [
            CGColor(red: 0.06, green: 0.10, blue: 0.22, alpha: 1.0),
            CGColor(red: 0.02, green: 0.04, blue: 0.08, alpha: 1.0)
        ] as CFArray
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0, 1]) {
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: width, y: height),
                options: []
            )
        }

        // Grid lines (subtle vertical & horizontal lines, brighter center axes).
        let cols = 16
        let rows = 9
        for c in 0...cols {
            let x = CGFloat(c) * CGFloat(width) / CGFloat(cols)
            let isCenter = c == cols / 2
            ctx.setStrokeColor(
                isCenter
                    ? CGColor(red: 0.2, green: 0.9, blue: 1.0, alpha: 0.9)
                    : CGColor(red: 0.45, green: 0.75, blue: 1.0, alpha: 0.35)
            )
            ctx.setLineWidth(isCenter ? 4 : 2)
            ctx.move(to: CGPoint(x: x, y: 0))
            ctx.addLine(to: CGPoint(x: x, y: CGFloat(height)))
            ctx.strokePath()
        }
        for r in 0...rows {
            let y = CGFloat(r) * CGFloat(height) / CGFloat(rows)
            let isCenter = r == rows / 2
            ctx.setStrokeColor(
                isCenter
                    ? CGColor(red: 0.2, green: 0.9, blue: 1.0, alpha: 0.9)
                    : CGColor(red: 0.45, green: 0.75, blue: 1.0, alpha: 0.35)
            )
            ctx.setLineWidth(isCenter ? 4 : 2)
            ctx.move(to: CGPoint(x: 0, y: y))
            ctx.addLine(to: CGPoint(x: CGFloat(width), y: y))
            ctx.strokePath()
        }

        // Diagonal crosshairs across the full frame to highlight depth warp.
        ctx.setStrokeColor(CGColor(red: 1.0, green: 0.75, blue: 0.2, alpha: 0.65))
        ctx.setLineWidth(3)
        ctx.move(to: .zero)
        ctx.addLine(to: CGPoint(x: width, y: height))
        ctx.move(to: CGPoint(x: width, y: 0))
        ctx.addLine(to: CGPoint(x: 0, y: height))
        ctx.strokePath()

        // High-visibility magenta + amber outer edge borders so any edge clipping shows immediately.
        ctx.setStrokeColor(CGColor(red: 1.0, green: 0.15, blue: 0.75, alpha: 1.0))
        ctx.setLineWidth(20)
        ctx.stroke(CGRect(x: 10, y: 10, width: CGFloat(width - 20), height: CGFloat(height - 20)))

        ctx.setStrokeColor(CGColor(red: 1.0, green: 0.85, blue: 0.2, alpha: 1.0))
        ctx.setLineWidth(5)
        ctx.stroke(CGRect(x: 34, y: 34, width: CGFloat(width - 68), height: CGFloat(height - 68)))

        // Corner markers + center banner using UIGraphicsPushContext.
        UIGraphicsPushContext(ctx)
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 82, weight: .black),
            .foregroundColor: UIColor.white
        ]
        let subtitleAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedSystemFont(ofSize: 34, weight: .bold),
            .foregroundColor: UIColor(red: 0.45, green: 0.92, blue: 1.0, alpha: 1.0)
        ]
        let cornerAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedSystemFont(ofSize: 44, weight: .heavy),
            .foregroundColor: UIColor(red: 1.0, green: 0.9, blue: 0.25, alpha: 1.0)
        ]

        let corners: [(String, CGPoint)] = [
            ("TL", CGPoint(x: 56, y: 48)),
            ("TR", CGPoint(x: width - 120, y: 48)),
            ("BL", CGPoint(x: 56, y: height - 102)),
            ("BR", CGPoint(x: width - 120, y: height - 102))
        ]
        for (label, origin) in corners {
            (label as NSString).draw(at: origin, withAttributes: cornerAttrs)
        }

        let title = "CURVED SCREEN TEST" as NSString
        let titleSize = title.size(withAttributes: titleAttrs)
        let titleOrigin = CGPoint(
            x: (CGFloat(width) - titleSize.width) / 2,
            y: CGFloat(height) * 0.40 - titleSize.height / 2
        )
        title.draw(at: titleOrigin, withAttributes: titleAttrs)

        let subtitle = "BORDER MUST REMAIN UNCLIPPED AT 800R" as NSString
        let subtitleSize = subtitle.size(withAttributes: subtitleAttrs)
        let subtitleOrigin = CGPoint(
            x: (CGFloat(width) - subtitleSize.width) / 2,
            y: titleOrigin.y + titleSize.height + 24
        )
        subtitle.draw(at: subtitleOrigin, withAttributes: subtitleAttrs)
        UIGraphicsPopContext()

        guard let cgImage = ctx.makeImage() else { return nil }
        return try? TextureResource(image: cgImage, options: .init(semantic: .color))
    }
}

private final class PreviewWidthBox {
    var value: Float = 0
}

private struct CurvedPreviewStageView: View {
    @Bindable var state: CurvedPreviewState
    let texture: TextureResource
    let onContentReady: (@MainActor () -> Void)?

    @State private var host: StreamVideoPlaneMesh.Host?
    @State private var entity: ModelEntity?
    @State private var hitMarker: ModelEntity?
    @State private var animatedInverseRadius: Float = 0
    @State private var colliderCooker = StreamVideoPlaneMesh.ColliderCooker()
    @State private var widthBox = PreviewWidthBox()
    @State private var lastLoggedSummary = ""

    var body: some View {
        GeometryReader3D { proxy in
            let containerSize = CGSize(width: proxy.size.width, height: proxy.size.height)
            let fitSize = calculateFitSize(containerSize: containerSize, aspect: 16.0 / 9.0)

            ZStack {
                RealityView { content in
                    let extents = content.convert(proxy.frame(in: .local), from: .local, to: .scene).extents
                    let physicalWidth = measuredPhysicalWidth(extents: extents, fallback: state.physicalWidth)
                    widthBox.value = physicalWidth
                    let initialInverse = StreamVideoPlaneMesh.targetInverseRadius(for: state.curvatureFraction)
                    let geometry = StreamVideoPlaneMesh.Geometry(
                        aspect: 9.0 / 16.0,
                        cornerRadiusFraction: 0.02,
                        curvatureFraction: state.curvatureFraction,
                        physicalWidth: physicalWidth,
                        depthPlacement: state.depthPlacement,
                        inverseRadiusOverride: initialInverse
                    )
                    do {
                        let createdHost = try StreamVideoPlaneMesh.Host(geometry: geometry)
                        host = createdHost
                        let modelEntity = ModelEntity(
                            mesh: createdHost.resource,
                            materials: [StreamVideoMaterialFactory.unlit(texture: texture)]
                        )
                        modelEntity.position = .zero
                        modelEntity.scale = .one
                        modelEntity.components.set(InputTargetComponent(allowedInputTypes: .all))
                        modelEntity.components.set(CollisionComponent(shapes: []))

                        var markerMaterial = UnlitMaterial(color: .systemYellow)
                        markerMaterial.blending = .opaque
                        let marker = ModelEntity(
                            mesh: .generateSphere(radius: 0.014),
                            materials: [markerMaterial]
                        )
                        marker.isEnabled = false
                        modelEntity.addChild(marker)
                        hitMarker = marker

                        entity = modelEntity
                        content.add(modelEntity)
                        schedulePreviewColliderCook(for: geometry)
                        logGeometry(geometry, phase: "make")
                    } catch {
                        NSLog("[CurvedPreview] Failed to create LowLevelMesh: %@", "\(error)")
                    }
                    publishPhysicalWidthIfNeeded(physicalWidth)
                    onContentReady?()
                } update: { content in
                    let extents = content.convert(proxy.frame(in: .local), from: .local, to: .scene).extents
                    let physicalWidth = measuredPhysicalWidth(extents: extents, fallback: resolvedPhysicalWidth)
                    widthBox.value = physicalWidth
                    syncMesh(
                        physicalWidth: physicalWidth,
                        inverseRadius: host?.geometry.inverseRadiusOverride ?? animatedInverseRadius,
                        phase: "resize"
                    )
                    publishPhysicalWidthIfNeeded(physicalWidth)
                }
                .frame(width: fitSize.width, height: fitSize.height)
                .frame(depth: 0)
                .gesture(
                    SpatialEventGesture(coordinateSpace: .local)
                        .targetedToAnyEntity()
                        .onChanged { value in
                            handlePreviewSpatialEvents(value)
                        }
                        .onEnded { value in
                            handlePreviewSpatialEvents(value)
                        }
                )
            }
            .position(x: containerSize.width / 2, y: containerSize.height / 2)
        }
        .glassBackgroundEffect(displayMode: .never)
        .persistentSystemOverlays(.hidden)
        .preferredSurroundingsEffect(state.dimSurroundings ? .dark : nil)
        .onChange(of: state.curvaturePercent, initial: true) { oldValue, newValue in
            let target = StreamVideoPlaneMesh.targetInverseRadius(for: Float(newValue / 100.0))
            if abs(oldValue - newValue) < 0.001 {
                animatedInverseRadius = target
            } else {
                withAnimation(.smooth(duration: 0.35)) {
                    animatedInverseRadius = target
                }
            }
        }
        .modifier(
            AnimatedCurvatureModifier(inverseRadius: animatedInverseRadius) { inverseRadius in
                syncMesh(physicalWidth: resolvedPhysicalWidth, inverseRadius: inverseRadius, phase: "anim")
            }
        )
        .onChange(of: state.depthPlacement) { _, _ in
            syncMesh(
                physicalWidth: resolvedPhysicalWidth,
                inverseRadius: host?.geometry.inverseRadiusOverride ?? animatedInverseRadius,
                phase: "depth"
            )
        }
    }

    private var resolvedPhysicalWidth: Float {
        widthBox.value > 0.01 ? widthBox.value : state.physicalWidth
    }

    private func syncMesh(physicalWidth: Float, inverseRadius: Float, phase: String) {
        let geometry = StreamVideoPlaneMesh.Geometry(
            aspect: 9.0 / 16.0,
            cornerRadiusFraction: 0.02,
            curvatureFraction: state.curvatureFraction,
            physicalWidth: physicalWidth,
            depthPlacement: state.depthPlacement,
            inverseRadiusOverride: inverseRadius
        )
        if let host, host.update(geometry) {
            schedulePreviewColliderCook(for: geometry)
            if let uv = state.lastHitUV {
                updateHitMarker(uv: uv, geometry: geometry)
            }
            logGeometry(geometry, phase: phase)
        }
    }

    private func schedulePreviewColliderCook(for geometry: StreamVideoPlaneMesh.Geometry) {
        colliderCooker.scheduleCook(for: geometry) { shape in
            entity?.components.set(CollisionComponent(shapes: [shape]))
            NSLog("[CurvedPreview] Cooked static collider mesh")
        }
    }

    private func handlePreviewSpatialEvents(_ value: EntityTargetValue<SpatialEventCollection>) {
        guard let entity,
              value.entity === entity,
              let geometry = host?.geometry else { return }

        for event in value.gestureValue {
            guard event.phase == .active || event.phase == .ended else { continue }
            let meshPos = value.convert(event.location3D, from: .local, to: entity)
            let uv = StreamVideoPlaneMesh.normalizedUV(fromMeshPosition: meshPos, geometry: geometry)
            updateHitMarker(uv: uv, geometry: geometry)
            Task { @MainActor in
                state.lastHitUV = uv
            }
            if event.phase == .ended {
                NSLog("[CurvedPreview] spatialHit mesh=(%.3f,%.3f,%.3f) uv=(%.3f,%.3f)",
                      meshPos.x, meshPos.y, meshPos.z, uv.x, uv.y)
            }
        }
    }

    private func updateHitMarker(uv: SIMD2<Float>, geometry: StreamVideoPlaneMesh.Geometry) {
        guard let hitMarker else { return }
        let p = StreamVideoPlaneMesh.surfacePoint(u: uv.x, v: uv.y, geometry: geometry)
        hitMarker.position = [p.x, p.y, p.z + 0.008]
        hitMarker.isEnabled = true
    }

    private func publishPhysicalWidthIfNeeded(_ physicalWidth: Float) {
        guard abs(physicalWidth - state.physicalWidth) > 0.005 else { return }
        Task { @MainActor in
            if abs(state.physicalWidth - physicalWidth) > 0.005 {
                state.physicalWidth = physicalWidth
            }
        }
    }

    private func calculateFitSize(containerSize: CGSize, aspect: CGFloat) -> CGSize {
        guard containerSize.width > 0, containerSize.height > 0 else { return .zero }
        let containerAspect = containerSize.width / containerSize.height
        if containerAspect > aspect {
            let h = containerSize.height
            return CGSize(width: h * aspect, height: h)
        } else {
            let w = containerSize.width
            return CGSize(width: w, height: w / aspect)
        }
    }

    private func measuredPhysicalWidth(extents: SIMD3<Float>, fallback: Float) -> Float {
        guard extents.x > 0.01, extents.y > 0.01 else { return fallback }
        let aspect: Float = 16.0 / 9.0
        let containerAspect = extents.x / extents.y
        return containerAspect > aspect ? extents.y * aspect : extents.x
    }

    private func logGeometry(_ geometry: StreamVideoPlaneMesh.Geometry, phase: String) {
        let m = StreamVideoPlaneMesh.metrics(for: geometry)
        let arcDeg = m.arcAngle * 180 / .pi
        let summary = String(
            format: "w=%.3f r=%.3f arc=%.1f sag=%.3f mode=%@ modal=%d",
            geometry.physicalWidth, m.radius, arcDeg, m.sagitta,
            geometry.depthPlacement.rawValue, state.useModalPresentation ? 1 : 0
        )
        guard summary != lastLoggedSummary else { return }
        lastLoggedSummary = summary
        NSLog("[CurvedPreview] %@ %@", phase, summary)
    }
}

private struct CurvedPreviewBottomOrnament: View {
    @Bindable var state: CurvedPreviewState
    @State private var keyboardInput = StreamKeyboardInput()

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 16) {
                Text(state.metricsSummary)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Slider(value: $state.curvaturePercent, in: 0...100, step: 1)
                    .frame(width: 180)

                HStack(spacing: 6) {
                    Button("Flat") { state.curvaturePercent = 0 }
                    Button("1500R") { state.curvaturePercent = 81 }
                    Button("800R") { state.curvaturePercent = 100 }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Picker("Depth", selection: $state.depthPlacement) {
                    Text("Recessed").tag(StreamVideoPlaneMesh.DepthPlacement.recessed)
                    Text("Forward").tag(StreamVideoPlaneMesh.DepthPlacement.forward)
                    Text("Center").tag(StreamVideoPlaneMesh.DepthPlacement.centered)
                }
                .pickerStyle(.segmented)
                .frame(width: 270)

                Toggle("Modal", isOn: $state.useModalPresentation)
                    .toggleStyle(.button)

                Toggle("Dim", isOn: $state.dimSurroundings)
                    .toggleStyle(.button)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .glassBackgroundEffect(in: Capsule())

            StreamControlBar(
                isEnded: false,
                is3DEnabled: false,
                canToggle3D: true,
                volume: $state.volume,
                showStats: $state.showStats,
                showKeyboard: $state.showKeyboard,
                onDisconnect: {},
                onToggle3D: {},
                onShow3DSettings: {},
                onOpenSettings: {},
                onToggleMute: {
                    state.volume = state.volume > 0 ? 0 : 0.72
                }
            )
            if state.showKeyboard {
                VirtualKeyboardView(input: keyboardInput)
            }
        }
        .padding(.top, 8)
    }
}
#endif

//
//  StreamTouchpadInput.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

import SwiftUI
import UIKit

/// Whole-screen touchpad mode. A one-finger drag moves the host mouse, a tap
/// clicks, and a two-finger drag scrolls. It uses UIKit gesture recognizers on
/// the stream view, so it receives gaze + pinch direct touches reliably.
@MainActor
final class StreamTouchpadInput: NSObject {
    private weak var view: UIView?
    private var pan: UIPanGestureRecognizer?
    private var tap: UITapGestureRecognizer?
    private var twoFingerTap: UITapGestureRecognizer?
    private var longPress: UILongPressGestureRecognizer?
    private var lastTranslation = CGPoint.zero
    private var moved = false

    // Curved 3D spatial touchpad state (used in Immersive Mode & curved windows)
    private struct SpatialTouchState {
        var startUV: SIMD2<Float>
        var lastUV: SIMD2<Float>
        var startTime: CFTimeInterval
        var moved: Bool = false
        var longPressFired: Bool = false
    }
    private var spatialTouches: [SpatialEventCollection.Event.ID: SpatialTouchState] = [:]
    private var spatialHadTwoFingers = false
    private var spatialMoveRemainderX: Double = 0
    private var spatialMoveRemainderY: Double = 0

    var chromeHidden = false
    var suppressRestoreTap = false
    private var suppressNextTapPending = false
    /// A single tap always restores the stream controls, even when this tap is
    /// being swallowed for anti-mistouch.
    var onTap: (() -> Void)?

    func suppressNextTap() {
        suppressNextTapPending = true
    }

    func install(on view: UIView) {
        remove()
        self.view = view

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 2
        pan.cancelsTouchesInView = false
        view.addGestureRecognizer(pan)
        self.pan = pan

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
        self.tap = tap

        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
        twoFingerTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        twoFingerTap.numberOfTouchesRequired = 2
        twoFingerTap.cancelsTouchesInView = false
        twoFingerTap.require(toFail: tap)
        view.addGestureRecognizer(twoFingerTap)
        self.twoFingerTap = twoFingerTap

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        longPress.minimumPressDuration = 0.55
        longPress.cancelsTouchesInView = false
        tap.require(toFail: longPress)
        view.addGestureRecognizer(longPress)
        self.longPress = longPress
    }

    func remove() {
        if let pan { pan.view?.removeGestureRecognizer(pan) }
        if let tap { tap.view?.removeGestureRecognizer(tap) }
        if let twoFingerTap { twoFingerTap.view?.removeGestureRecognizer(twoFingerTap) }
        if let longPress { longPress.view?.removeGestureRecognizer(longPress) }
        pan = nil
        tap = nil
        twoFingerTap = nil
        longPress = nil
        view = nil
        lastTranslation = .zero
        moved = false
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let view = gesture.view else { return }
        let translation = gesture.translation(in: view)

        switch gesture.state {
        case .began:
            lastTranslation = .zero
            moved = false

        case .changed:
            let dx = translation.x - lastTranslation.x
            let dy = translation.y - lastTranslation.y
            guard abs(dx) + abs(dy) > 0.5 else { return }
            moved = true

            if gesture.numberOfTouches >= 2 {
                let height = max(view.bounds.height, 1)
                let multiplier = 120.0 * 20.0 / height
                let scrollY = Int32(clamping: Int((dy * multiplier).rounded()))
                let scrollX = Int32(clamping: Int((-dx * multiplier).rounded()))
                if scrollY != 0 {
                    LiSendHighResScrollEvent(Int16(clamping: scrollY))
                }
                if scrollX != 0 {
                    LiSendHighResHScrollEvent(Int16(clamping: scrollX))
                }
            } else {
                LiSendMouseMoveEvent(
                    Int16(clamping: Int32((dx * 4).rounded())),
                    Int16(clamping: Int32((dy * 4).rounded()))
                )
            }
            lastTranslation = translation

        case .ended:
            reset()

        case .cancelled, .failed:
            reset()

        default:
            break
        }
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        onTap?()
        if suppressNextTapPending {
            suppressNextTapPending = false
            return
        }
        if chromeHidden && suppressRestoreTap { return }
        click(button: 0x01)
    }

    @objc private func handleTwoFingerTap(_ gesture: UITapGestureRecognizer) {
        if chromeHidden && suppressRestoreTap { return }
        click(button: 0x03)
    }

    /// Long press is the right-click gesture used by the old gaze input.
    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, !moved else { return }
        if chromeHidden && suppressRestoreTap { return }
        click(button: 0x03)
    }

    private func click(button: Int32) {
        LiSendMouseButtonEvent(0x07, button)
        LiSendMouseButtonEvent(0x08, button)
    }

    private func reset() {
        lastTranslation = .zero
        moved = false
    }

    // MARK: - Curved 3D Spatial Touchpad Input

    func handleSpatialEvent(
        id: SpatialEventCollection.Event.ID,
        phase: SpatialEventCollection.Event.Phase,
        normalizedUV: SIMD2<Float>
    ) {
        let now = CACurrentMediaTime()
        switch phase {
        case .active:
            if var state = spatialTouches[id] {
                let totalDist = hypot(
                    Double(normalizedUV.x - state.startUV.x) * 1280.0,
                    Double(normalizedUV.y - state.startUV.y) * 720.0
                )
                if totalDist > 6.0 {
                    state.moved = true
                }

                let dx = Double(normalizedUV.x - state.lastUV.x) * 1280.0
                let dy = Double(normalizedUV.y - state.lastUV.y) * 720.0
                state.lastUV = normalizedUV

                if !state.moved, !state.longPressFired, spatialTouches.count == 1, now - state.startTime >= 0.55 {
                    state.longPressFired = true
                    if !(chromeHidden && suppressRestoreTap) {
                        click(button: 0x03)
                    }
                } else if state.moved, abs(dx) + abs(dy) > 0.25 {
                    if spatialTouches.count >= 2 {
                        let settings = StreamSettingsStore.shared
                        let multiplier = 120.0 * 10.0 * settings.scrollSpeed / 720.0
                        let sign = settings.invertScroll ? -1.0 : 1.0
                        let scrollY = Int32(clamping: Int((dy * multiplier * sign).rounded()))
                        let scrollX = Int32(clamping: Int((-dx * multiplier).rounded()))
                        if scrollY != 0 {
                            LiSendHighResScrollEvent(Int16(clamping: scrollY))
                        }
                        if scrollX != 0 {
                            LiSendHighResHScrollEvent(Int16(clamping: scrollX))
                        }
                    } else {
                        spatialMoveRemainderX += dx * 4.0
                        spatialMoveRemainderY += dy * 4.0
                        let wholeX = spatialMoveRemainderX.rounded(.towardZero)
                        let wholeY = spatialMoveRemainderY.rounded(.towardZero)
                        if wholeX != 0 || wholeY != 0 {
                            spatialMoveRemainderX -= wholeX
                            spatialMoveRemainderY -= wholeY
                            LiSendMouseMoveEvent(
                                Int16(clamping: Int32(wholeX)),
                                Int16(clamping: Int32(wholeY))
                            )
                        }
                    }
                }
                spatialTouches[id] = state
            } else {
                spatialTouches[id] = SpatialTouchState(
                    startUV: normalizedUV,
                    lastUV: normalizedUV,
                    startTime: now
                )
                if spatialTouches.count >= 2 {
                    spatialHadTwoFingers = true
                }
            }

        case .ended:
            guard let state = spatialTouches.removeValue(forKey: id) else { return }
            if spatialTouches.isEmpty {
                let wasTwoFinger = spatialHadTwoFingers
                spatialHadTwoFingers = false
                spatialMoveRemainderX = 0
                spatialMoveRemainderY = 0
                if !state.moved && !state.longPressFired {
                    onTap?()
                    if suppressNextTapPending {
                        suppressNextTapPending = false
                        return
                    }
                    if chromeHidden && suppressRestoreTap { return }
                    click(button: wasTwoFinger ? 0x03 : 0x01)
                }
            }

        case .cancelled:
            spatialTouches.removeValue(forKey: id)
            if spatialTouches.isEmpty {
                spatialHadTwoFingers = false
                spatialMoveRemainderX = 0
                spatialMoveRemainderY = 0
            }

        @unknown default:
            break
        }
    }
}

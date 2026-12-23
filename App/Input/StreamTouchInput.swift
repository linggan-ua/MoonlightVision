//
//  StreamTouchInput.swift
//  MoonlightVision
//
//  Created by Linggan-ua.
//

import Foundation
import SwiftUI
import UIKit

/// Handles gaze + pinch / direct touches on the picture. visionOS delivers a
/// pinch as a direct `UITouch`; forwarding it with `LiSendTouchEvent` makes the
/// host see a real touchscreen contact rather than moving the mouse.
@MainActor
protocol StreamDirectTouchDelegate: AnyObject {
    func directTouchesBegan(_ touches: Set<UITouch>, in view: UIView)
    func directTouchesMoved(_ touches: Set<UITouch>, in view: UIView)
    func directTouchesEnded(_ touches: Set<UITouch>, in view: UIView)
    func directTouchesCancelled(_ touches: Set<UITouch>, in view: UIView)
}

@MainActor
final class StreamTouchInput: StreamDirectTouchDelegate {
    private var touchIDs: [ObjectIdentifier: UInt32] = [:]
    private var spatialTouchIDs: [SpatialEventCollection.Event.ID: UInt32] = [:]
    private var nextID: UInt32 = 1
    /// While the mouse has hidden the controls, the first gaze tap only
    /// restores them. Suppress that whole contact so it cannot click the host.
    private var chromeHidden = false
    private var suppressRestoreTap = false
    private var suppressedTouches = Set<ObjectIdentifier>()
    private var suppressedSpatialTouches = Set<SpatialEventCollection.Event.ID>()
    private var suppressNextContactPending = false
    private var size = StreamInputSize(
        hostWidth: 1920,
        hostHeight: 1080,
        displayedWidth: 1920,
        displayedHeight: 1080
    )

    private struct TouchpadContact {
        var start: CGPoint
        var last: CGPoint
    }

    private var touchpadContacts: [ObjectIdentifier: TouchpadContact] = [:]
    private var touchpadCentroid: CGPoint?
    private var touchpadMoved = false
    private var touchpadTwoFinger = false
    private var touchpadLongPressFired = false
    private var touchpadLongPressTask: Task<Void, Never>?
    private var touchpadMoveRemainderX: Double = 0
    private var touchpadMoveRemainderY: Double = 0

    private var touchpadMode: Bool {
        StreamSettingsStore.shared.mouseInputMode == .touchpad
    }

    /// Fallback used when the host does not advertise touch/pen support.
    private weak var fallbackTouch: UITouch?
    private var fallbackSpatialID: SpatialEventCollection.Event.ID?
    private var fallbackPressed = false

    func updateStreamSize(_ size: StreamInputSize) {
        self.size = size
    }

    func setChromeHidden(_ hidden: Bool) {
        chromeHidden = hidden
    }

    func setSuppressRestoreTap(_ value: Bool) {
        suppressRestoreTap = value
    }

    /// Swallows the next direct contact. Used for the touch that releases mouse
    /// capture so it does not also click the host.
    func suppressNextContact() {
        suppressNextContactPending = true
    }

    func directTouchesBegan(_ touches: Set<UITouch>, in view: UIView) {
        for touch in touches where touch.type == .direct {
            if suppressNextContactPending {
                suppressNextContactPending = false
                suppressedTouches.insert(ObjectIdentifier(touch))
                continue
            }
            if chromeHidden && suppressRestoreTap {
                suppressedTouches.insert(ObjectIdentifier(touch))
                continue
            }
            if touchpadMode {
                beginTouchpadTouch(touch, in: view)
                continue
            }
            let id = nextID
            nextID &+= 1
            touchIDs[ObjectIdentifier(touch)] = id
            send(event: Self.downEvent, touch: touch, id: id, in: view)
        }
    }

    func directTouchesMoved(_ touches: Set<UITouch>, in view: UIView) {
        for touch in touches where touch.type == .direct {
            if suppressedTouches.contains(ObjectIdentifier(touch)) { continue }
            if touchpadMode {
                moveTouchpadTouch(touch, in: view)
                continue
            }
            guard let id = touchIDs[ObjectIdentifier(touch)] else { continue }
            send(event: Self.moveEvent, touch: touch, id: id, in: view)
        }
    }

    func directTouchesEnded(_ touches: Set<UITouch>, in view: UIView) {
        for touch in touches where touch.type == .direct {
            let key = ObjectIdentifier(touch)
            if suppressedTouches.remove(key) != nil { continue }
            if touchpadMode {
                endTouchpadTouch(touch, in: view)
                continue
            }
            guard let id = touchIDs.removeValue(forKey: key) else { continue }
            send(event: Self.upEvent, touch: touch, id: id, in: view)
        }
    }

    func directTouchesCancelled(_ touches: Set<UITouch>, in view: UIView) {
        for touch in touches where touch.type == .direct {
            let key = ObjectIdentifier(touch)
            if suppressedTouches.remove(key) != nil { continue }
            if touchpadMode {
                touchpadContacts.removeValue(forKey: key)
                if touchpadContacts.isEmpty {
                    resetTouchpadState()
                }
                continue
            }
            guard let id = touchIDs.removeValue(forKey: key) else { continue }
            if hostSupportsTouch {
                _ = LiSendTouchEvent(
                    Self.cancelEvent,
                    id,
                    0, 0, 0, 0, 0,
                    Self.unknownRotation
                )
            }
        }
        if fallbackPressed, let fallbackTouch {
            fallbackRelease(fallbackTouch, in: view)
        }
        fallbackTouch = nil
    }

    private func beginTouchpadTouch(_ touch: UITouch, in view: UIView) {
        let key = ObjectIdentifier(touch)
        let point = touch.location(in: view)
        if touchpadContacts.isEmpty {
            resetTouchpadState()
            touchpadLongPressTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(550))
                guard let self,
                      !Task.isCancelled,
                      self.touchpadContacts.count == 1,
                      !self.touchpadMoved,
                      !self.touchpadLongPressFired else { return }
                self.touchpadLongPressFired = true
                LiSendMouseButtonEvent(0x07, 0x03)
                LiSendMouseButtonEvent(0x08, 0x03)
            }
        }
        touchpadContacts[key] = TouchpadContact(start: point, last: point)
        if touchpadContacts.count >= 2 {
            touchpadLongPressTask?.cancel()
            touchpadLongPressTask = nil
            touchpadTwoFinger = true
            touchpadCentroid = centroid(of: touchpadContacts)
        }
    }

    private func moveTouchpadTouch(_ touch: UITouch, in view: UIView) {
        let key = ObjectIdentifier(touch)
        guard var contact = touchpadContacts[key] else { return }
        let point = touch.location(in: view)

        if hypot(point.x - contact.start.x, point.y - contact.start.y) > 6.0 {
            touchpadMoved = true
            touchpadLongPressTask?.cancel()
            touchpadLongPressTask = nil
        }

        if touchpadContacts.count >= 2 {
            contact.last = point
            touchpadContacts[key] = contact
            let centre = centroid(of: touchpadContacts)
            if let previous = touchpadCentroid {
                let dx = centre.x - previous.x
                let dy = centre.y - previous.y
                if abs(dx) + abs(dy) > 0.5 {
                    touchpadMoved = true
                    let settings = StreamSettingsStore.shared
                    let height = max(view.bounds.height, 1)
                    let multiplier = 120.0 * 10.0 * settings.scrollSpeed / height
                    let sign = settings.invertScroll ? -1.0 : 1.0
                    let scrollY = Int32(clamping: Int((dy * multiplier * sign).rounded()))
                    let scrollX = Int32(clamping: Int((-dx * multiplier).rounded()))
                    if scrollY != 0 {
                        LiSendHighResScrollEvent(Int16(clamping: scrollY))
                    }
                    if scrollX != 0 {
                        LiSendHighResHScrollEvent(Int16(clamping: scrollX))
                    }
                }
            }
            touchpadCentroid = centre
        } else {
            let dx = point.x - contact.last.x
            let dy = point.y - contact.last.y
            if touchpadMoved && abs(dx) + abs(dy) > 0.25 {
                touchpadMoveRemainderX += Double(dx) * 4.0
                touchpadMoveRemainderY += Double(dy) * 4.0
                let wholeX = touchpadMoveRemainderX.rounded(.towardZero)
                let wholeY = touchpadMoveRemainderY.rounded(.towardZero)
                if wholeX != 0 || wholeY != 0 {
                    touchpadMoveRemainderX -= wholeX
                    touchpadMoveRemainderY -= wholeY
                    LiSendMouseMoveEvent(
                        Int16(clamping: Int32(wholeX)),
                        Int16(clamping: Int32(wholeY))
                    )
                }
            }
            contact.last = point
            touchpadContacts[key] = contact
        }
    }

    private func endTouchpadTouch(_ touch: UITouch, in view: UIView) {
        let key = ObjectIdentifier(touch)
        guard touchpadContacts.removeValue(forKey: key) != nil else { return }
        guard touchpadContacts.isEmpty else {
            if touchpadContacts.count == 1 {
                touchpadCentroid = nil
            }
            return
        }

        let wasMoved = touchpadMoved
        let wasTwoFinger = touchpadTwoFinger
        let wasLongPress = touchpadLongPressFired
        resetTouchpadState()

        if !wasMoved && !wasLongPress {
            if wasTwoFinger {
                LiSendMouseButtonEvent(0x07, 0x03)
                LiSendMouseButtonEvent(0x08, 0x03)
            } else {
                LiSendMouseButtonEvent(0x07, 0x01)
                LiSendMouseButtonEvent(0x08, 0x01)
            }
        }
    }

    private func resetTouchpadState() {
        touchpadLongPressTask?.cancel()
        touchpadLongPressTask = nil
        touchpadCentroid = nil
        touchpadMoved = false
        touchpadTwoFinger = false
        touchpadLongPressFired = false
        touchpadMoveRemainderX = 0
        touchpadMoveRemainderY = 0
    }

    private func centroid(of contacts: [ObjectIdentifier: TouchpadContact]) -> CGPoint {
        guard !contacts.isEmpty else { return .zero }
        let sum = contacts.values.reduce(CGPoint.zero) { partial, contact in
            CGPoint(x: partial.x + contact.last.x, y: partial.y + contact.last.y)
        }
        return CGPoint(
            x: sum.x / CGFloat(contacts.count),
            y: sum.y / CGFloat(contacts.count)
        )
    }

    /// Cancels every active contact. Called on stream teardown/focus loss.
    func cancelAll() {
        if hostSupportsTouch {
            _ = LiSendTouchEvent(
                Self.cancelAllEvent,
                0, 0, 0, 0, 0, 0,
                Self.unknownRotation
            )
        }
        if fallbackPressed {
            LiSendMouseButtonEvent(0x08, Int32(0x01))
        }
        fallbackPressed = false
        fallbackTouch = nil
        fallbackSpatialID = nil
        touchIDs.removeAll()
        spatialTouchIDs.removeAll()
        suppressedTouches.removeAll()
        suppressedSpatialTouches.removeAll()
        touchpadContacts.removeAll()
        resetTouchpadState()
    }

    /// Forwards curved 3D RealityKit spatial pinch events using unprojected `[0, 1]²` UV coordinates.
    func handleSpatialEvent(
        id: SpatialEventCollection.Event.ID,
        phase: SpatialEventCollection.Event.Phase,
        normalizedUV: SIMD2<Float>
    ) {
        guard !touchpadMode else { return }
        let normalized = CGPoint(x: CGFloat(normalizedUV.x), y: CGFloat(normalizedUV.y))

        switch phase {
        case .active:
            if suppressedSpatialTouches.contains(id) { return }
            if let touchID = spatialTouchIDs[id] {
                dispatchEvent(Self.moveEvent, id: touchID, normalized: normalized, uiTouch: nil, spatialID: id)
            } else {
                if suppressNextContactPending {
                    suppressNextContactPending = false
                    suppressedSpatialTouches.insert(id)
                    return
                }
                if chromeHidden && suppressRestoreTap {
                    suppressedSpatialTouches.insert(id)
                    return
                }
                let touchID = nextID
                nextID &+= 1
                spatialTouchIDs[id] = touchID
                dispatchEvent(Self.downEvent, id: touchID, normalized: normalized, uiTouch: nil, spatialID: id)
            }
        case .ended:
            if suppressedSpatialTouches.remove(id) != nil { return }
            guard let touchID = spatialTouchIDs.removeValue(forKey: id) else { return }
            dispatchEvent(Self.upEvent, id: touchID, normalized: normalized, uiTouch: nil, spatialID: id)
        default:
            if suppressedSpatialTouches.remove(id) != nil { return }
            guard let touchID = spatialTouchIDs.removeValue(forKey: id) else { return }
            dispatchEvent(Self.cancelEvent, id: touchID, normalized: normalized, uiTouch: nil, spatialID: id)
        }
    }

    // MARK: - Sending

    private static let hoverEvent = UInt8(LI_TOUCH_EVENT_HOVER)
    private static let downEvent = UInt8(LI_TOUCH_EVENT_DOWN)
    private static let upEvent = UInt8(LI_TOUCH_EVENT_UP)
    private static let moveEvent = UInt8(LI_TOUCH_EVENT_MOVE)
    private static let cancelEvent = UInt8(LI_TOUCH_EVENT_CANCEL)
    private static let cancelAllEvent = UInt8(LI_TOUCH_EVENT_CANCEL_ALL)
    private static let unknownRotation = UInt16(LI_ROT_UNKNOWN)

    private var hostSupportsTouch: Bool {
        (LiGetHostFeatureFlags() & UInt32(LI_FF_PEN_TOUCH_EVENTS)) != 0
    }

    private func send(
        event: UInt8,
        touch: UITouch,
        id: UInt32,
        in view: UIView
    ) {
        guard let normalized = normalizedLocation(of: touch, in: view) else { return }
        dispatchEvent(event, id: id, normalized: normalized, uiTouch: touch, spatialID: nil)
    }

    private func dispatchEvent(
        _ event: UInt8,
        id: UInt32,
        normalized: CGPoint,
        uiTouch: UITouch?,
        spatialID: SpatialEventCollection.Event.ID?
    ) {
        if hostSupportsTouch {
            // Touch coordinates are normalized over the whole host frame; in
            // side-by-side 3D the picture shows one eye's half, so compress
            // the horizontal axis into that half.
            let hostX = normalized.x * size.displayedFractionX
            _ = LiSendTouchEvent(
                event,
                id,
                Float(hostX),
                Float(normalized.y),
                1.0,
                0,
                0,
                Self.unknownRotation
            )
            return
        }

        // Sunshine hosts that don't support touch fall back to an absolute
        // mouse contact: down presses, move positions, up releases.
        let matchesActiveFallback = (uiTouch != nil && fallbackTouch === uiTouch)
            || (spatialID != nil && fallbackSpatialID == spatialID)

        switch event {
        case Self.downEvent:
            sendFallbackPosition(normalized)
            if !fallbackPressed {
                fallbackPressed = true
                fallbackTouch = uiTouch
                fallbackSpatialID = spatialID
                LiSendMouseButtonEvent(0x07, Int32(0x01))
            }
        case Self.moveEvent:
            if matchesActiveFallback {
                sendFallbackPosition(normalized)
            }
        case Self.upEvent:
            if matchesActiveFallback {
                sendFallbackPosition(normalized)
                releaseFallbackMouseButton()
            }
        case Self.cancelEvent:
            if matchesActiveFallback {
                releaseFallbackMouseButton()
            }
        default:
            break
        }
    }

    private func sendFallbackPosition(_ normalized: CGPoint) {
        let x = Int32((normalized.x * CGFloat(size.displayedWidth)).rounded(.down))
        let y = Int32((normalized.y * CGFloat(size.displayedHeight)).rounded(.down))
        LiSendMousePositionEvent(
            Int16(clamping: x),
            Int16(clamping: y),
            Int16(clamping: size.hostWidth),
            Int16(clamping: size.hostHeight)
        )
    }

    private func fallbackRelease(_ touch: UITouch, in view: UIView) {
        releaseFallbackMouseButton()
    }

    private func releaseFallbackMouseButton() {
        guard fallbackPressed else { return }
        fallbackPressed = false
        fallbackTouch = nil
        fallbackSpatialID = nil
        LiSendMouseButtonEvent(0x08, Int32(0x01))
    }

    private func normalizedLocation(of touch: UITouch, in view: UIView) -> CGPoint? {
        let geometry = MouseInputGeometry(
            viewSize: view.bounds.size,
            streamWidth: size.displayedWidth,
            streamHeight: size.displayedHeight
        )
        return geometry.normalizedPoint(for: touch.location(in: view))
    }
}

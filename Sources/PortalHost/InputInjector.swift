import AppKit
import CoreGraphics
import PortalKit

/// Turns the phone's touches and keys into real Mac mouse/keyboard events.
/// Needs the Accessibility permission.
final class InputInjector {
    private let source = CGEventSource(stateID: .hidSystemState)
    private var leftDown = false
    private var rightDown = false
    private var lastClick: (time: TimeInterval, point: CGPoint, count: Int64) = (0, .zero, 0)
    /// The on-screen rectangle (global points) the phone is looking at.
    var area: () -> CGRect = { CGDisplayBounds(CGMainDisplayID()) }

    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func promptForTrust() {
        let opt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([opt: true] as CFDictionary)
    }

    func handle(_ c: Control) {
        switch c {
        case let .pointer(kind, x, y, button): pointer(kind, x, y, button)
        case let .scroll(dx, dy): scroll(dx, dy)
        case let .key(code, down, flags): key(code, down, CGEventFlags(rawValue: flags))
        case let .text(s): type(s)
        case let .magnify(phase, amount): TrackpadGesture.magnify(phase: phase, amount: amount)
        default: break
        }
    }

    func releaseAll() {
        let p = CGEvent(source: nil)?.location ?? .zero
        if leftDown { post(.leftMouseUp, p, .left) }
        if rightDown { post(.rightMouseUp, p, .right) }
        leftDown = false; rightDown = false
    }

    private func point(_ x: Double, _ y: Double) -> CGPoint {
        let b = area()
        return CGPoint(x: b.minX + min(max(x, 0), 1) * b.width, y: b.minY + min(max(y, 0), 1) * b.height)
    }

    private func pointer(_ kind: PointerKind, _ x: Double, _ y: Double, _ button: MouseButton) {
        let p = point(x, y)
        switch kind {
        case .move:
            let type: CGEventType = leftDown ? .leftMouseDragged : rightDown ? .rightMouseDragged : .mouseMoved
            post(type, p, leftDown ? .left : .right)
        case .down:
            let now = ProcessInfo.processInfo.systemUptime
            let near = hypot(p.x - lastClick.point.x, p.y - lastClick.point.y) < 8
            let count: Int64 = (now - lastClick.time < NSEvent.doubleClickInterval && near) ? lastClick.count + 1 : 1
            lastClick = (now, p, count)
            if button == .left { leftDown = true } else { rightDown = true }
            post(button == .left ? .leftMouseDown : .rightMouseDown, p, button == .left ? .left : .right, clicks: count)
        case .up:
            if button == .left { leftDown = false } else { rightDown = false }
            post(button == .left ? .leftMouseUp : .rightMouseUp, p, button == .left ? .left : .right, clicks: lastClick.count)
        }
    }

    private func post(_ type: CGEventType, _ p: CGPoint, _ button: CGMouseButton, clicks: Int64 = 1) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: clicks)
        e.postFromPortal()
    }

    private func scroll(_ dx: Double, _ dy: Double) {
        guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                              wheel1: Int32(dy.rounded()), wheel2: Int32(dx.rounded()), wheel3: 0) else { return }
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.postFromPortal()
    }

    private func key(_ code: UInt16, _ down: Bool, _ flags: CGEventFlags) {
        guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        e.flags = flags
        e.postFromPortal()
    }

    private func type(_ s: String) {
        for ch in s {
            if ch == "\n" { key(36, true, []); key(36, false, []); continue }
            let utf16 = Array(String(ch).utf16)
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                e.flags = []
                e.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                e.postFromPortal()
            }
        }
    }
}

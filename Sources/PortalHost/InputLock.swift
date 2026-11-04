import CoreGraphics
import Foundation

/// Every keyboard and mouse event Portal creates for the phone carries this
/// tag, so the input lock can tell it apart from someone at the Mac.
let portalEventTag: Int64 = 0x504F_5254_414C   // "PORTAL"

extension CGEvent {
    func postFromPortal() {
        setIntegerValueField(.eventSourceUserData, value: portalEventTag)
        post(tap: .cghidEventTap)
    }
}

/// While the privacy curtain is up, the Mac's own keyboard, trackpad and mouse
/// do nothing; only input from the phone gets through. It lifts with the
/// curtain, and also by itself if Portal Host quits or the phone disconnects.
@MainActor
enum InputLock {
    private static var tap: CFMachPort?
    private static var source: CFRunLoopSource?
    static var isOn: Bool { tap != nil }

    static func set(_ on: Bool) {
        on ? start() : stop()
    }

    private static func start() {
        guard tap == nil else { return }
        let callback: CGEventTapCallBack = { _, type, event, _ in
            // macOS switches a tap off if it ever stalls; switch it straight back on.
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = InputLock.rawTap { CGEvent.tapEnable(tap: t, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            if event.getIntegerValueField(.eventSourceUserData) == portalEventTag
                || event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid()) {
                return Unmanaged.passUnretained(event)
            }
            return nil   // from the Mac's own keyboard, trackpad or mouse: dropped
        }
        guard let t = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: CGEventMask.max, callback: callback, userInfo: nil) else { return }
        let src = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        tap = t; source = src
        rawTap = t
    }

    private static func stop() {
        guard let t = tap else { return }
        CGEvent.tapEnable(tap: t, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(t)
        tap = nil; source = nil; rawTap = nil
    }

    /// Read from the tap callback, which can't touch main-actor state.
    nonisolated(unsafe) static var rawTap: CFMachPort?
}

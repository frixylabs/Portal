import CoreGraphics

// macOS has no public API for trackpad gestures, so pinch-to-zoom is sent the
// way the trackpad driver sends it: a "gesture" event (type 29) carrying a zoom
// value. The field numbers below are those undocumented CoreGraphics fields.
@_silgen_name("CGEventSetIntegerValueField")
private func setIntField(_ event: CGEvent, _ field: UInt32, _ value: Int64)
@_silgen_name("CGEventSetDoubleValueField")
private func setDoubleField(_ event: CGEvent, _ field: UInt32, _ value: Double)

enum TrackpadGesture {
    private static let eventTypeField: UInt32 = 55      // the event's type
    private static let gestureType: Int64 = 29          // NSEventTypeGesture
    private static let hidTypeField: UInt32 = 110       // which gesture
    private static let hidZoom: Int64 = 8               // pinch / magnify
    private static let zoomValueField: UInt32 = 113     // amount
    private static let phaseField: UInt32 = 132         // 1 began, 2 changed, 4 ended

    static func magnify(phase: Int, amount: Double) {
        guard let e = CGEvent(source: nil) else { return }
        setIntField(e, eventTypeField, gestureType)
        setIntField(e, hidTypeField, hidZoom)
        setIntField(e, phaseField, Int64(phase))
        setDoubleField(e, zoomValueField, amount)
        e.setIntegerValueField(.eventSourceUserData, value: portalEventTag)
        e.post(tap: .cgSessionEventTap)
    }
}

import UIKit
import AVFoundation
import SwiftUI
import PortalKit

enum ControlMode: String, CaseIterable { case trackpad, touch }

/// Shows the Mac's screen and turns gestures into mouse input.
///
/// Trackpad mode (default): drag one finger to move the pointer, tap to click,
/// two-finger tap to right-click, two fingers to scroll, touch-and-hold then
/// move to drag. Touch mode: tap/drag exactly where you touch.
/// Both: pinch to zoom the picture; while zoomed it follows the pointer.
final class RemoteScreenView: UIView, UIGestureRecognizerDelegate, UIKeyInput, UIPointerInteractionDelegate {
    private final class VideoView: UIView {
        override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
        var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    }

    private let video = VideoView()
    var renderer: AVSampleBufferVideoRenderer { video.displayLayer.sampleBufferRenderer }
    var send: (Control) -> Void = { _ in }
    var mode: ControlMode = .trackpad
    var streamSize = CGSize(width: 16, height: 10) { didSet { setNeedsLayout() } }

    // Sticky modifiers from the key bar (⌘ ⌥ ⌃ ⇧), applied to the next key.
    var stickyFlags: UInt64 = 0 { didSet { onStickyChange(stickyFlags) } }
    var onStickyChange: (UInt64) -> Void = { _ in }

    private var zoom: CGFloat = 1
    private var offset = CGPoint.zero
    private var cursor = CGPoint(x: 0.5, y: 0.5)   // normalised, trackpad mode
    private var dragging = false
    private var pinching = false
    private var pinchStart: (zoom: CGFloat, center: CGPoint, offset: CGPoint) = (1, .zero, .zero)
    private var momentum: CADisplayLink?
    private var scrollVelocity = CGPoint.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        video.displayLayer.videoGravity = .resize
        video.isUserInteractionEnabled = false
        addSubview(video)
        isMultipleTouchEnabled = true
        setupGestures()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Geometry

    private var fitRect: CGRect {
        AVMakeRect(aspectRatio: streamSize, insideRect: bounds)
    }

    private var contentRect: CGRect {
        let fit = fitRect
        let size = CGSize(width: fit.width * zoom, height: fit.height * zoom)
        var o = CGPoint(x: fit.midX - size.width / 2 + offset.x, y: fit.midY - size.height / 2 + offset.y)
        o.x = size.width > bounds.width ? min(0, max(bounds.width - size.width, o.x)) : bounds.midX - size.width / 2
        o.y = size.height > bounds.height ? min(0, max(bounds.height - size.height, o.y)) : bounds.midY - size.height / 2
        return CGRect(origin: o, size: size)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let r = contentRect
        video.frame = r
        // store the clamped offset so further pans start from what's visible
        let fit = fitRect
        offset = CGPoint(x: r.midX - fit.midX, y: r.midY - fit.midY)
        CATransaction.commit()
    }

    private func normalised(_ p: CGPoint) -> CGPoint {
        let r = contentRect
        return CGPoint(x: min(max((p.x - r.minX) / r.width, 0), 1), y: min(max((p.y - r.minY) / r.height, 0), 1))
    }

    /// When zoomed in, slide the picture so the pointer stays on screen.
    private func follow(_ n: CGPoint) {
        guard zoom > 1.01 else { return }
        let r = contentRect
        let p = CGPoint(x: r.minX + n.x * r.width, y: r.minY + n.y * r.height)
        let margin: CGFloat = 60
        var dx: CGFloat = 0, dy: CGFloat = 0
        if p.x < margin { dx = margin - p.x } else if p.x > bounds.width - margin { dx = bounds.width - margin - p.x }
        if p.y < margin { dy = margin - p.y } else if p.y > bounds.height - margin { dy = bounds.height - margin - p.y }
        if dx != 0 || dy != 0 { offset.x += dx; offset.y += dy; setNeedsLayout() }
    }

    // MARK: Gestures

    private func setupGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap))
        let twoTap = UITapGestureRecognizer(target: self, action: #selector(onTwoFingerTap))
        twoTap.numberOfTouchesRequired = 2
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(onHold))
        hold.minimumPressDuration = 0.35
        let pan = UIPanGestureRecognizer(target: self, action: #selector(onPan))
        pan.maximumNumberOfTouches = 1
        pan.require(toFail: hold)
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(onScroll))
        scroll.minimumNumberOfTouches = 2; scroll.maximumNumberOfTouches = 2
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(onPinch))
        // Finger gestures only; a trackpad or mouse gets its own, below.
        let fingers = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        for g in [tap, twoTap, hold, pan, scroll, pinch] as [UIGestureRecognizer] {
            g.allowedTouchTypes = fingers
            g.delegate = self
            addGestureRecognizer(g)
        }
        setupPointer()
    }

    // MARK: Trackpad and mouse (iPad Magic Keyboard, Bluetooth mouse)
    //
    // The pointer maps straight onto the Mac's screen: where it is on the
    // picture is where the Mac's pointer goes. The iPad's own pointer is hidden.

    private func setupPointer() {
        let pointerOnly = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(onHover))
        let click = UITapGestureRecognizer(target: self, action: #selector(onPointerClick))
        click.buttonMaskRequired = .primary
        click.allowedTouchTypes = pointerOnly
        let rightClick = UITapGestureRecognizer(target: self, action: #selector(onPointerRightClick))
        rightClick.buttonMaskRequired = .secondary
        rightClick.allowedTouchTypes = pointerOnly
        let drag = UIPanGestureRecognizer(target: self, action: #selector(onPointerDrag))
        drag.allowedTouchTypes = pointerOnly
        drag.maximumNumberOfTouches = 1
        // Two-finger trackpad scrolling and mouse wheels arrive as scroll events with no touches.
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(onWheel))
        wheel.allowedScrollTypesMask = .all
        wheel.allowedTouchTypes = []
        for g in [hover, click, rightClick, drag, wheel] as [UIGestureRecognizer] { addGestureRecognizer(g) }
        addInteraction(UIPointerInteraction(delegate: self))
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        .hidden()   // the Mac draws its own pointer in the picture
    }

    @objc private func onHover(_ g: UIHoverGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        cursor = normalised(g.location(in: self))
        pointer(.move, cursor)
    }

    @objc private func onPointerClick(_ g: UITapGestureRecognizer) {
        stopMomentum()
        cursor = normalised(g.location(in: self))
        click(at: cursor)
    }

    @objc private func onPointerRightClick(_ g: UITapGestureRecognizer) {
        cursor = normalised(g.location(in: self))
        click(at: cursor, .right)
    }

    @objc private func onPointerDrag(_ g: UIPanGestureRecognizer) {
        let n = normalised(g.location(in: self))
        cursor = n
        switch g.state {
        case .began: pointer(.move, n); pointer(.down, n); dragging = true
        case .changed: pointer(.move, n)
        default: pointer(.up, n); dragging = false
        }
    }

    @objc private func onWheel(_ g: UIPanGestureRecognizer) {
        let d = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        // iPadOS already applies the trackpad's own momentum to these.
        let k = streamSize.width / max(fitRect.width, 1) / max(traitCollection.displayScale, 1) * 1.2
        if d != .zero { send(.scroll(dx: d.x * k, dy: d.y * k)) }
    }

    func gestureRecognizer(_ a: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith b: UIGestureRecognizer) -> Bool {
        (a is UIPinchGestureRecognizer && b is UIPanGestureRecognizer) || (b is UIPinchGestureRecognizer && a is UIPanGestureRecognizer)
    }

    private func pointer(_ kind: PointerKind, _ n: CGPoint, _ b: MouseButton = .left) {
        send(.pointer(kind: kind, x: n.x, y: n.y, button: b))
    }

    private func click(at n: CGPoint, _ b: MouseButton = .left) {
        pointer(.move, n); pointer(.down, n, b); pointer(.up, n, b)
    }

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        stopMomentum()
        if mode == .touch { cursor = normalised(g.location(in: self)) }
        click(at: cursor)
    }

    @objc private func onTwoFingerTap(_ g: UITapGestureRecognizer) {
        if mode == .touch { cursor = normalised(g.location(in: self)) }
        click(at: cursor, .right)
    }

    @objc private func onHold(_ g: UILongPressGestureRecognizer) {
        switch mode {
        case .touch:
            // touch mode: hold = right-click where you are
            if g.state == .began { cursor = normalised(g.location(in: self)); click(at: cursor, .right) }
        case .trackpad:
            // trackpad mode: hold, then move = drag (select text, move windows)
            switch g.state {
            case .began:
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                dragging = true; pointer(.down, cursor); lastHold = g.location(in: self)
            case .changed:
                let p = g.location(in: self)
                moveCursor(by: CGPoint(x: p.x - lastHold.x, y: p.y - lastHold.y), velocity: 0)
                lastHold = p
            default:
                if dragging { pointer(.up, cursor); dragging = false }
            }
        }
    }
    private var lastHold = CGPoint.zero

    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        guard !pinching else { return }
        switch mode {
        case .trackpad:
            let d = g.translation(in: self)
            g.setTranslation(.zero, in: self)
            let v = g.velocity(in: self)
            moveCursor(by: d, velocity: hypot(v.x, v.y))
        case .touch:
            let n = normalised(g.location(in: self))
            cursor = n
            switch g.state {
            case .began: pointer(.move, n); pointer(.down, n); dragging = true
            case .changed: pointer(.move, n)
            default: pointer(.up, n); dragging = false
            }
        }
    }

    private func moveCursor(by d: CGPoint, velocity: CGFloat) {
        // Pointer acceleration: slow moves are precise, fast flicks cross the screen.
        let accel = 1.2 + min(velocity / 900, 2.0)
        let w = fitRect.width, h = fitRect.height
        guard w > 0, h > 0 else { return }
        cursor.x = min(max(cursor.x + d.x * accel / w, 0), 1)
        cursor.y = min(max(cursor.y + d.y * accel / h, 0), 1)
        pointer(.move, cursor)
        follow(cursor)
    }

    @objc private func onScroll(_ g: UIPanGestureRecognizer) {
        guard !pinching else { return }
        stopMomentum()
        let d = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        if mode == .touch, g.state == .began {
            cursor = normalised(g.location(in: self)); pointer(.move, cursor)
        }
        // Scale finger points to Mac points so content tracks the fingers.
        let k = streamSize.width / max(fitRect.width, 1) / max(UIScreen.main.scale, 1) * 1.4
        send(.scroll(dx: d.x * k, dy: d.y * k))
        if g.state == .ended {
            let v = g.velocity(in: self)
            scrollVelocity = CGPoint(x: v.x * k / 60, y: v.y * k / 60)
            startMomentum()
        }
    }

    private func startMomentum() {
        guard hypot(scrollVelocity.x, scrollVelocity.y) > 2 else { return }
        momentum = CADisplayLink(target: self, selector: #selector(momentumTick))
        momentum?.preferredFrameRateRange = .init(minimum: 60, maximum: 60, preferred: 60)
        momentum?.add(to: .main, forMode: .common)
    }

    @objc private func momentumTick() {
        scrollVelocity.x *= 0.93; scrollVelocity.y *= 0.93
        if hypot(scrollVelocity.x, scrollVelocity.y) < 0.5 { return stopMomentum() }
        send(.scroll(dx: scrollVelocity.x, dy: scrollVelocity.y))
    }

    private func stopMomentum() { momentum?.invalidate(); momentum = nil }

    @objc private func onPinch(_ g: UIPinchGestureRecognizer) {
        let c = g.location(in: self)
        switch g.state {
        case .began:
            pinchStart = (zoom, c, offset)
        case .changed:
            if !pinching && abs(g.scale - 1) > 0.08 { pinching = true; stopMomentum() }
            guard pinching else { return }
            let newZoom = min(max(pinchStart.zoom * g.scale, 1), 5)
            // keep the point under the fingers fixed, and follow the fingers as they move
            let fit = fitRect
            let anchor = CGPoint(x: pinchStart.center.x - (fit.midX + pinchStart.offset.x),
                                 y: pinchStart.center.y - (fit.midY + pinchStart.offset.y))
            let ratio = newZoom / pinchStart.zoom
            offset = CGPoint(x: c.x - fit.midX - anchor.x * ratio, y: c.y - fit.midY - anchor.y * ratio)
            zoom = newZoom
            setNeedsLayout()
        default:
            pinching = false
            if zoom < 1.05 { zoom = 1; offset = .zero; UIView.animate(withDuration: 0.2) { self.layoutIfNeeded() } }
        }
    }

    // MARK: Used by the iPad trackpad panel

    /// Relative pointer movement; `padWidth` is the trackpad's width in points.
    func trackpadMove(by d: CGPoint, velocity: CGFloat, padWidth: CGFloat) {
        guard padWidth > 0, streamSize.width > 0 else { return }
        // Like a MacBook: slow strokes are precise, quick flicks cross the screen.
        let accel = 0.9 + min(velocity / 1100, 1.8)
        let aspect = streamSize.width / max(streamSize.height, 1)
        cursor.x = min(max(cursor.x + d.x * accel / padWidth, 0), 1)
        cursor.y = min(max(cursor.y + d.y * accel * aspect / padWidth, 0), 1)
        pointer(.move, cursor)
        follow(cursor)
    }

    func trackpadClick(_ b: MouseButton) {
        stopMomentum()
        click(at: cursor, b)
    }

    func trackpadButton(down: Bool) {
        if down { stopMomentum(); dragging = true; pointer(.down, cursor) }
        else if dragging { dragging = false; pointer(.up, cursor) }
    }

    func trackpadScroll(dx: CGFloat, dy: CGFloat) {
        stopMomentum()
        send(.scroll(dx: dx, dy: dy))
    }

    /// Keeps scrolling after the fingers lift, slowing down like a real trackpad.
    func trackpadMomentum(vx: CGFloat, vy: CGFloat) {
        scrollVelocity = CGPoint(x: vx, y: vy)
        startMomentum()
    }

    func resetZoom() {
        zoom = 1; offset = .zero
        UIView.animate(withDuration: 0.25) { self.setNeedsLayout(); self.layoutIfNeeded() }
    }

    func releaseButtons() {
        stopMomentum()
        if dragging { pointer(.up, cursor); dragging = false }
    }

    // MARK: Keyboard (soft keyboard + hardware keyboard)

    override var canBecomeFirstResponder: Bool { true }
    /// No iPadOS three-finger undo/redo/copy/paste: those fingers are meant for the Mac.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
    var hasText: Bool { true }   // so backspace always reaches us
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardType: UIKeyboardType = .default   // every installed keyboard: Hebrew, Arabic, …

    private lazy var keyBar: UIView = {
        let host = UIHostingController(rootView: KeyBar(view: self))
        host.view.backgroundColor = .clear
        host.view.frame = CGRect(x: 0, y: 0, width: 100, height: 52)
        host.view.autoresizingMask = .flexibleWidth
        host.sizingOptions = []
        return host.view
    }()
    override var inputAccessoryView: UIView? { keyBar }

    func insertText(_ text: String) {
        if stickyFlags != 0, text.count == 1, let ch = text.lowercased().first, let code = MacKey.forCharacter[ch] {
            tapKey(code)
            return
        }
        if text == "\n" { tapKey(MacKey.returnKey); return }
        send(.text(text))
    }

    func deleteBackward() { tapKey(MacKey.delete) }

    /// Presses and releases a key with any sticky modifiers, then clears them.
    func tapKey(_ code: UInt16, extraFlags: UInt64 = 0) {
        let f = stickyFlags | extraFlags
        send(.key(code: code, down: true, flags: f))
        send(.key(code: code, down: false, flags: f))
        if stickyFlags != 0 { stickyFlags = 0 }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !forward(presses, down: true) { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !forward(presses, down: false) { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !forward(presses, down: false) { super.pressesCancelled(presses, with: event) }
    }

    /// Keys whose press was sent as typed text; their release is swallowed.
    private var typedKeys: Set<UIKeyboardHIDUsage> = []

    private func forward(_ presses: Set<UIPress>, down: Bool) -> Bool {
        var handled = false
        for p in presses {
            guard let key = p.key else { continue }
            // Plain typing goes as the characters the iPad's own keyboard language
            // produces (Hebrew, Arabic, …), whatever input language the Mac is set to.
            if down, let text = Self.typedText(key) {
                send(.text(text))
                typedKeys.insert(key.keyCode)
                handled = true
                continue
            }
            if !down, typedKeys.remove(key.keyCode) != nil { handled = true; continue }
            // Shortcuts, arrows, Return, Delete, function keys: the physical key.
            guard let code = MacKey.forHID(key.keyCode) else { continue }
            send(.key(code: code, down: down, flags: MacKey.flags(key.modifierFlags)))
            handled = true
        }
        return handled
    }

    private static func typedText(_ key: UIKey) -> String? {
        guard key.modifierFlags.intersection([.command, .control, .alternate]).isEmpty else { return nil }
        let text = key.characters
        guard !text.isEmpty else { return nil }
        for u in text.unicodeScalars {
            // control characters (Return, Tab, Delete, Esc) and the private range iOS uses for arrows/function keys
            if u.value < 0x20 || u.value == 0x7F || (0xF700...0xF8FF).contains(u.value) { return nil }
        }
        return text
    }
}

/// The row above the soft keyboard: sticky modifiers and keys iOS doesn't have.
struct KeyBar: View {
    let view: RemoteScreenView
    @State private var flags: UInt64 = 0

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                mod("⌘", MacKey.commandFlag); mod("⌥", MacKey.optionFlag); mod("⌃", MacKey.controlFlag); mod("⇧", MacKey.shiftFlag)
                Divider().frame(height: 24)
                key("esc", MacKey.escape); key("tab", MacKey.tab)
                key("←", MacKey.left); key("↑", MacKey.up); key("↓", MacKey.down); key("→", MacKey.right)
                key("⌦", MacKey.forwardDelete)
                Divider().frame(height: 24)
                Button { view.tapKey(MacKey.space, extraFlags: MacKey.commandFlag) } label: { label("Spotlight") }
                Button { view.tapKey(MacKey.missionControl) } label: { label("Mission Ctrl") }
                Button { view.resignFirstResponder() } label: { label("⌨︎↓") }
            }
            .padding(.horizontal, 8)
        }
        .frame(height: 52)
        .background(.ultraThinMaterial)
        .onAppear { view.onStickyChange = { flags = $0 } }
    }

    private func mod(_ title: String, _ bit: UInt64) -> some View {
        let on = flags & bit != 0
        return Button { view.stickyFlags ^= bit } label: {
            Text(title).font(.system(size: 17, weight: .semibold)).frame(minWidth: 38, minHeight: 36)
                .background(on ? Color.accentColor : Color.secondary.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
                .foregroundStyle(on ? .white : .primary)
        }
    }

    private func key(_ title: String, _ code: UInt16) -> some View {
        Button { view.tapKey(code) } label: { label(title) }
    }

    private func label(_ s: String) -> some View {
        Text(s).font(.system(size: 15, weight: .medium)).padding(.horizontal, 10).frame(minHeight: 36)
            .background(Color.secondary.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
            .foregroundStyle(.primary)
    }
}

struct RemoteScreen: UIViewRepresentable {
    let view: RemoteScreenView
    func makeUIView(context: Context) -> RemoteScreenView { view }
    func updateUIView(_ v: RemoteScreenView, context: Context) {}
}

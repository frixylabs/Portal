import UIKit
import SwiftUI
import PortalKit

/// A MacBook-style trackpad for iPad. Reads raw touches (not gesture
/// recognizers) so it can tell taps, scrolls, pinches, drags and four-finger
/// swipes apart the way macOS does:
///
/// one finger moves · tap clicks · two-finger tap right-clicks · two fingers
/// scroll · pinch zooms · double-tap-and-hold then move drags · three fingers
/// drag; three or four fingers left/right switch desktops, up Mission Control,
/// down the app's windows; four fingers spreading apart show the desktop and
/// pinching together open Apps.
final class TrackpadView: UIView {
    weak var screen: RemoteScreenView?

    private enum Mode { case undecided, move, tapDrag, scroll, pinch, swipe }

    private var touches: Set<UITouch> = []
    private var mode: Mode = .undecided
    private var maxFingers = 0
    private var started = 0.0
    private var travelled: CGFloat = 0
    private var lastCentroid = CGPoint.zero
    private var lastTime = 0.0
    private var velocity = CGPoint.zero          // points per second, for scroll momentum
    private var pinchStart: CGFloat = 0
    private var lastSpread: CGFloat = 0
    private var swipe = CGPoint.zero
    private var fanStart: CGFloat = 0             // average finger distance from their centre, 3+ fingers
    private var fanNow: CGFloat = 0
    private var lastTap: (time: Double, point: CGPoint)?
    private var armedForDrag = false
    private var fingersDropped = false            // some fingers lifted: wait for the rest
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError() }

    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    // MARK: Touches

    override func touchesBegan(_ new: Set<UITouch>, with event: UIEvent?) {
        let now = CACurrentMediaTime()
        if touches.isEmpty {
            mode = .undecided; maxFingers = 0; started = now; travelled = 0
            swipe = .zero; velocity = .zero; fingersDropped = false
            let p = new.first!.location(in: self)
            // A second touch soon after a tap, in the same spot: ready to drag.
            if let t = lastTap, now - t.time < 0.3, hypot(p.x - t.point.x, p.y - t.point.y) < 50 { armedForDrag = true }
            else { armedForDrag = false }
        }
        touches.formUnion(new)
        maxFingers = max(maxFingers, touches.count)
        // Fingers added mid-gesture change what the gesture is.
        if touches.count >= 2, mode == .move || mode == .undecided { mode = .undecided; armedForDrag = false }
        lastCentroid = centroid(); lastTime = now
        if touches.count == 2 { pinchStart = spread(); lastSpread = pinchStart }
        if touches.count >= 3 { fanStart = fan(); fanNow = fanStart; swipe = .zero }
    }

    override func touchesMoved(_ moved: Set<UITouch>, with event: UIEvent?) {
        guard !touches.isEmpty, !fingersDropped else { return }
        let now = CACurrentMediaTime()
        let c = centroid()
        let d = CGPoint(x: c.x - lastCentroid.x, y: c.y - lastCentroid.y)
        let dt = max(now - lastTime, 1.0 / 240)
        lastCentroid = c; lastTime = now
        travelled += hypot(d.x, d.y)
        let speed = hypot(d.x, d.y) / dt
        velocity = CGPoint(x: velocity.x * 0.6 + d.x / dt * 0.4, y: velocity.y * 0.6 + d.y / dt * 0.4)
        guard let screen else { return }

        switch touches.count {
        case 1:
            if mode == .undecided, travelled > 3 {
                mode = armedForDrag ? .tapDrag : .move
                if mode == .tapDrag { screen.trackpadButton(down: true); haptic.impactOccurred() }
            }
            if mode == .move || mode == .tapDrag { screen.trackpadMove(by: d, velocity: speed, padWidth: bounds.width) }

        case 2:
            let s = spread()
            if mode == .undecided {
                if abs(s - pinchStart) > 24 {
                    mode = .pinch
                    screen.send(.magnify(phase: 1, amount: 0))
                } else if travelled > 6 {
                    mode = .scroll
                }
            }
            if mode == .scroll {
                screen.trackpadScroll(dx: d.x * scrollScale, dy: d.y * scrollScale)
            } else if mode == .pinch, lastSpread > 0 {
                screen.send(.magnify(phase: 2, amount: Double(s / lastSpread - 1)))
            }
            lastSpread = s

        default:
            // Three or more fingers: a swipe, decided when they lift.
            mode = .swipe
            swipe.x += d.x; swipe.y += d.y
            fanNow = fan()
        }
    }

    override func touchesEnded(_ ended: Set<UITouch>, with event: UIEvent?) { lift(ended) }
    override func touchesCancelled(_ ended: Set<UITouch>, with event: UIEvent?) { lift(ended) }

    private func lift(_ ended: Set<UITouch>) {
        touches.subtract(ended)
        if !touches.isEmpty {
            // Some fingers still down: a two-finger scroll losing one finger shouldn't turn into a pointer move.
            if mode != .move && mode != .tapDrag { fingersDropped = true }
            lastCentroid = centroid()
            return
        }
        finish()
    }

    private func finish() {
        guard let screen else { return }
        let now = CACurrentMediaTime()
        let isTap = now - started < 0.28 && travelled < 10
        switch mode {
        case .undecided where isTap:
            switch maxFingers {
            case 1:
                screen.trackpadClick(.left); haptic.impactOccurred()
                lastTap = armedForDrag ? nil : (now, lastCentroid)
            case 2:
                screen.trackpadClick(.right); haptic.impactOccurred()
            default: break
            }
            return
        case .tapDrag:
            screen.trackpadButton(down: false)
        case .scroll:
            screen.trackpadMomentum(vx: velocity.x * scrollScale / 60, vy: velocity.y * scrollScale / 60)
        case .pinch:
            screen.send(.magnify(phase: 4, amount: 0))
        case .swipe:
            let ratio = fanStart > 0 ? fanNow / fanStart : 1
            let slid = hypot(swipe.x, swipe.y)
            // Fingers spreading or pinching more than they slide: the MacBook spread/pinch gestures.
            if maxFingers >= 4, abs(ratio - 1) > 0.25, slid < fanStart * abs(ratio - 1) * 2 + 40 {
                screen.send(.action(ratio > 1 ? .showDesktop : .appsLauncher))
            } else if abs(swipe.x) > abs(swipe.y), abs(swipe.x) > 60 {
                // Like macOS: swipe left to go to the desktop on the right.
                screen.send(.action(swipe.x < 0 ? .spaceRight : .spaceLeft))
            } else if abs(swipe.y) > 60 {
                screen.send(.action(swipe.y < 0 ? .missionControl : .appWindows))
            }
        default: break
        }
        lastTap = nil
    }

    /// Finger points → Mac scroll pixels.
    private var scrollScale: CGFloat { 2.2 }

    private func centroid() -> CGPoint {
        guard !touches.isEmpty else { return lastCentroid }
        let pts = touches.map { $0.location(in: self) }
        return CGPoint(x: pts.map(\.x).reduce(0, +) / CGFloat(pts.count), y: pts.map(\.y).reduce(0, +) / CGFloat(pts.count))
    }

    /// How spread out the fingers are: average distance from their centre.
    private func fan() -> CGFloat {
        let pts = touches.map { $0.location(in: self) }
        guard pts.count >= 2 else { return 0 }
        let c = centroid()
        return pts.map { hypot($0.x - c.x, $0.y - c.y) }.reduce(0, +) / CGFloat(pts.count)
    }

    private func spread() -> CGFloat {
        let pts = touches.map { $0.location(in: self) }
        guard pts.count >= 2 else { return 0 }
        return hypot(pts[0].x - pts[1].x, pts[0].y - pts[1].y)
    }
}

struct TrackpadSurface: UIViewRepresentable {
    let screen: RemoteScreenView
    func makeUIView(context: Context) -> TrackpadView {
        let v = TrackpadView()
        v.screen = screen
        return v
    }
    func updateUIView(_ v: TrackpadView, context: Context) { v.screen = screen }
}

/// The lower part of the iPad in trackpad mode: a big trackpad, shaped like a MacBook's.
struct TrackpadPanel: View {
    let screen: RemoteScreenView

    var body: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height * 1.6
            let width = landscape ? geo.size.width * 0.62 : geo.size.width - 40
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(LinearGradient(colors: [Color(white: 0.20), Color(white: 0.15)], startPoint: .top, endPoint: .bottom))
                    .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
                    .shadow(color: .black.opacity(0.5), radius: 10, y: 4)
                TrackpadSurface(screen: screen)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
            .frame(width: width, height: geo.size.height - 32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(white: 0.07))
    }
}

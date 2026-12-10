// touchmouse: make any HID touchscreen behave like a touch Mac.
// The touchscreen is found automatically (HID Digitizer page, Touch Screen usage).
//
//   touchmouse --displays           list displays and their indexes
//   touchmouse --probe              print raw HID element values while you touch
//   touchmouse [--display N] [--invert-scroll] [--scroll-speed X] [--glide S] [--show-cursor] [--no-hold-ring]
//       tap = click, double-tap = double-click, drag = scroll, hold then drag = drag,
//       hold = right-click, two-finger tap = right-click, two-finger drag = scroll,
//       pinch = zoom, three-finger swipe = Mission Control / App Exposé / switch desktop.
//       The pointer hides while you touch and comes back when the mouse moves
//       (--show-cursor keeps it visible). A ring fills around a held finger
//       (--no-hold-ring turns it off). --glide S sets how long a flick coasts
//       (seconds for the speed to fall to about a third; default 0.65).
//
// Needs Input Monitoring + Accessibility permission for the app running it (Terminal).

import Cocoa
import IOKit.hid

setvbuf(stdout, nil, _IONBF, 0)
let args = CommandLine.arguments
let probe = args.contains("--probe")

func activeDisplays() -> [CGDirectDisplayID] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var n: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &n)
    return Array(ids.prefix(Int(n)))
}

if args.contains("--displays") {
    for (i, d) in activeDisplays().enumerated() {
        let b = CGDisplayBounds(d)
        print("[\(i)] id=\(d) \(Int(b.width))x\(Int(b.height)) at (\(Int(b.origin.x)),\(Int(b.origin.y)))"
              + (CGDisplayIsMain(d) != 0 ? " main" : "")
              + (CGDisplayIsBuiltin(d) != 0 ? " builtin" : ""))
    }
    exit(0)
}

var displayIndex = 0
if let i = args.firstIndex(of: "--display"), i + 1 < args.count, let n = Int(args[i + 1]) {
    displayIndex = n
} else if let m = activeDisplays().firstIndex(where: { CGDisplayIsMain($0) != 0 }) {
    displayIndex = m
}
let displays = activeDisplays()
guard displayIndex < displays.count else {
    print("no display with index \(displayIndex)"); exit(1)
}

// Per-finger state, keyed by the finger's HID collection.
struct Contact {
    var x = 0.0, y = 0.0   // normalized 0...1
    var tip = false
}
var contacts: [Int: Contact] = [:]

// Gestures, modelled on the trackpad and the touchscreen MacBook Pro:
//   one finger, lift            -> click (two quick taps -> double-click)
//   one finger, move            -> scroll (flick for momentum)
//   one finger, hold, move      -> drag (select text, move windows)
//   one finger, hold, lift      -> right-click
//   two fingers, tap            -> right-click
//   two fingers, move together  -> scroll (flick for momentum; sideways = back/forward in browsers)
//   two fingers, pinch          -> zoom
//   three fingers, swipe        -> up: Mission Control, down: App Exposé, left/right: switch desktop
// Scrolls carry trackpad scroll phases, so apps do their own smooth scrolling and edge bounce.
enum Mode { case idle, pending, held, panning, dragging, twoFinger, scrolling, pinching, swiping, consumed }
var mode = Mode.idle
var primaryKey = 0
var startPoint = CGPoint.zero
var lastPoint = CGPoint.zero
var lastTapTime = Date.distantPast
var lastTapPoint = CGPoint.zero
var clickCount: Int64 = 1
var longPressTimer: Timer?
var scrollRemainder = CGPoint.zero
var scrollVelocity = CGPoint.zero     // points/second, measured when the finger lifts
var scrollHistory: [(t: Date, p: CGPoint)] = []   // recent scroll positions, for the flick speed
var scrollTotal = CGPoint.zero
var lastScrollTime = Date()
var momentumTimer: Timer?
var twoStartTime = Date(), twoStartCentroid = CGPoint.zero, twoStartSpread = 0.0
var lastCentroid = CGPoint.zero, lastSpread = 0.0
var swipeStart = CGPoint.zero, swipeFingers = 0, swipeFired = false

let dragThreshold = 12.0          // points a finger may wander before a tap becomes a drag
let longPressDelay = 0.6          // seconds
let glideTime: Double = {         // --glide S: momentum time constant in seconds
    if let i = args.firstIndex(of: "--glide"), i + 1 < args.count, let v = Double(args[i + 1]), v > 0 { return v }
    return 0.65
}()
let flickWindow = 0.08            // seconds of movement before lift-off that set the flick speed
let pinchThreshold = 15.0         // change in finger spread (points) that makes two fingers a pinch
let swipeThreshold = 80.0         // points three fingers must travel to trigger a swipe
let twoFingerTapTime = 0.35       // seconds
let scrollGain: Double = {                 // --scroll-speed X (1.0 = finger speed)
    if let i = args.firstIndex(of: "--scroll-speed"), i + 1 < args.count, let v = Double(args[i + 1]), v > 0 { return v }
    return 1.0
}()
let scrollDirection = args.contains("--invert-scroll") ? -1.0 : 1.0
let hideCursorWhileTouching = !args.contains("--show-cursor")

func point(_ c: Contact) -> CGPoint {
    let b = CGDisplayBounds(displays[displayIndex])
    return CGPoint(x: b.origin.x + c.x * b.width, y: b.origin.y + c.y * b.height)
}

var lastPosted = CGPoint.zero         // where touchmouse last put the pointer
var lastTouchTime = Date.distantPast

func post(_ type: CGEventType, _ p: CGPoint, clicks: Int64 = 1, button: CGMouseButton = .left) {
    guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
    e.flags = []                      // a Control left over from a swipe must not turn a tap into a Control-click
    e.setIntegerValueField(.mouseEventClickState, value: clicks)
    e.post(tap: .cghidEventTap)
    lastPosted = p
}

func pressKey(_ code: CGKeyCode, flags: CGEventFlags) {
    for down in [true, false] {
        guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
        e.flags = flags
        e.post(tap: .cghidEventTap)
    }
}

func centroid(_ fingers: [Contact]) -> CGPoint {
    let pts = fingers.map(point)
    return CGPoint(x: pts.map(\.x).reduce(0, +) / Double(pts.count),
                   y: pts.map(\.y).reduce(0, +) / Double(pts.count))
}

// Mean distance of the fingers from their centroid.
func spread(_ fingers: [Contact]) -> Double {
    let c = centroid(fingers)
    return fingers.map(point).map { hypot($0.x - c.x, $0.y - c.y) }.reduce(0, +) / Double(fingers.count)
}

// MARK: press-and-hold ring
// A glass disc appears under a held finger and a ring of light fills around it, pulses
// when the hold counts as a right-click, and bursts outward when the right-click fires.
// macOS 26 and later get Liquid Glass; older versions a frosted-blur disc.
// --no-hold-ring turns it off.

let showHoldRing = !args.contains("--no-hold-ring")
let ringAppearDelay = 0.15        // seconds; quick taps never show the ring
let ringDiameter: CGFloat = 62    // the ring of light, big enough to show around a fingertip
let glassDiameter: CGFloat = 76   // the glass disc behind it
let ringWindowSize: CGFloat = 140 // room for the burst

final class HoldRing {
    let window: NSWindow
    var container: CALayer { stage.layer! }   // scaled and faded as one, glass included
    let stage: NSView
    let track = CAShapeLayer()
    let arc = CAShapeLayer()
    var appearTimer: Timer?
    var generation = 0            // stale fade-outs must not hide a newer ring

    init() {
        let frame = NSRect(x: 0, y: 0, width: ringWindowSize, height: ringWindowSize)
        window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)))
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        let root = NSView(frame: frame)
        root.wantsLayer = true
        window.contentView = root
        stage = NSView(frame: frame)
        stage.wantsLayer = true
        root.addSubview(stage)
        centreAnchor()

        let disc = NSRect(x: frame.midX - glassDiameter / 2, y: frame.midY - glassDiameter / 2,
                          width: glassDiameter, height: glassDiameter)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: disc)
            glass.style = .clear
            glass.cornerRadius = glassDiameter / 2
            stage.addSubview(glass)
        } else {
            let blur = NSVisualEffectView(frame: disc)
            blur.material = .hudWindow
            blur.blendingMode = .behindWindow
            blur.state = .active
            blur.wantsLayer = true
            blur.layer?.cornerRadius = glassDiameter / 2
            blur.layer?.masksToBounds = true
            stage.addSubview(blur)
        }

        let ringView = NSView(frame: frame)
        ringView.wantsLayer = true
        stage.addSubview(ringView)
        let c = CGPoint(x: frame.midX, y: frame.midY), r = ringDiameter / 2
        let path = CGMutablePath()   // starts at 12 o'clock and runs clockwise
        path.addArc(center: c, radius: r, startAngle: .pi / 2, endAngle: .pi / 2 - 2 * .pi, clockwise: true)
        for l in [track, arc] {
            l.frame = frame
            l.path = path
            l.fillColor = nil
            l.lineCap = .round
            ringView.layer?.addSublayer(l)
        }
        track.lineWidth = 4
        track.strokeColor = NSColor.white.withAlphaComponent(0.22).cgColor
        arc.lineWidth = 4
        arc.strokeColor = NSColor.white.withAlphaComponent(0.95).cgColor
        arc.shadowColor = NSColor.white.cgColor   // a soft glow, like light caught in the glass
        arc.shadowOpacity = 0.9
        arc.shadowRadius = 4
        arc.shadowOffset = .zero
    }

    // AppKit's screen list is never refreshed here (no NSApplication event loop), so after
    // sleep or a display change its idea of the screen can be stale and the ring lands in
    // the wrong place. Use the window server's live main-display height instead.
    func place(centredOn p: CGPoint) {
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        window.setFrameOrigin(NSPoint(x: p.x - ringWindowSize / 2, y: primaryHeight - p.y - ringWindowSize / 2))
    }

    // Scale about the centre, not the bottom-left corner. AppKit resets a view's layer
    // geometry when the window is shown, so this is applied again before each animation.
    func centreAnchor() {
        now {
            stage.layer!.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            stage.layer!.position = CGPoint(x: stage.bounds.midX, y: stage.bounds.midY)
        }
    }

    func now(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    // p is in CoreGraphics global coordinates (origin top-left of the main display).
    func begin(at p: CGPoint, holdTime: Double) {
        guard showHoldRing else { return }
        appearTimer?.invalidate()
        generation += 1
        appearTimer = Timer.scheduledTimer(withTimeInterval: ringAppearDelay, repeats: false) { [self] _ in
            appearTimer = nil
            place(centredOn: p)
            now {
                container.removeAllAnimations()
                arc.removeAllAnimations()
                container.opacity = 1
                container.transform = CATransform3DIdentity
                arc.strokeEnd = 1
            }
            window.orderFrontRegardless()
            centreAnchor()

            CATransaction.begin()
            let fill = CABasicAnimation(keyPath: "strokeEnd")
            fill.fromValue = 0
            fill.toValue = 1
            fill.duration = max(holdTime - ringAppearDelay, 0.05)
            arc.add(fill, forKey: "fill")
            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = 0
            fadeIn.toValue = 1
            fadeIn.duration = 0.1
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 0.7
            grow.toValue = 1
            grow.duration = 0.15
            grow.timingFunction = CAMediaTimingFunction(name: .easeOut)
            container.add(fadeIn, forKey: "fadeIn")
            container.add(grow, forKey: "grow")
            CATransaction.commit()
        }
    }

    // The hold now counts: a short pulse says "lift for right-click".
    func complete() {
        guard showHoldRing, window.isVisible else { return }
        let pulse = CAKeyframeAnimation(keyPath: "transform.scale")
        pulse.values = [1, 1.15, 1]
        pulse.keyTimes = [0, 0.4, 1]
        pulse.duration = 0.22
        pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
        centreAnchor()
        container.add(pulse, forKey: "pulse")
    }

    // The right-click fired: burst outward and fade.
    func fire() { finish(scale: 1.6, duration: 0.25) }

    // The finger lifted early, moved, or another finger landed: just fade.
    func cancel() {
        appearTimer?.invalidate()
        appearTimer = nil
        finish(scale: 0.85, duration: 0.12)
    }

    func finish(scale: CGFloat, duration: Double) {
        guard showHoldRing, window.isVisible else { return }
        let gen = generation
        centreAnchor()
        now {
            container.opacity = 0
            container.transform = CATransform3DMakeScale(scale, scale, 1)
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        let size = CABasicAnimation(keyPath: "transform.scale")
        size.fromValue = 1
        size.toValue = scale
        for a in [fade, size] {
            a.duration = duration
            a.timingFunction = CAMediaTimingFunction(name: .easeOut)
        }
        container.add(fade, forKey: "fadeOut")
        container.add(size, forKey: "burst")
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.05) { [self] in
            if generation == gen { window.orderOut(nil) }
        }
    }
}

// An accessory app may put windows on screen without a Dock icon or menu bar.
NSApplication.shared.setActivationPolicy(.accessory)
let holdRing = HoldRing()

func cancelLongPress() {
    if longPressTimer != nil { holdRing.cancel() }
    longPressTimer?.invalidate()
    longPressTimer = nil
}

// MARK: pointer hiding (the private CGS call lets a background process hide it)

var cursorHidden = false
var hideCount = 0                     // CGDisplayHideCursor calls not yet balanced by a show
var lastHide = Date.distantPast
if hideCursorWhileTouching,
   let mainSym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSMainConnectionID"),
   let setSym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSSetConnectionProperty") {
    typealias MainFn = @convention(c) () -> Int32
    typealias SetFn = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
    let cid = unsafeBitCast(mainSym, to: MainFn.self)()
    _ = unsafeBitCast(setSym, to: SetFn.self)(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
}

// macOS brings the pointer back on its own at times (another app comes to the front, the
// pointer crosses a text field or link), and it can no longer tell us whether the pointer is
// visible. So while a finger is down, hide it again every 0.3 s and remember how many times.
func hidePointer(force: Bool = false) {
    guard hideCursorWhileTouching, force || !cursorHidden || Date().timeIntervalSince(lastHide) > 0.3 else { return }
    CGDisplayHideCursor(CGMainDisplayID())
    hideCount += 1
    lastHide = Date()
    cursorHidden = true
}

func showPointer() {
    guard cursorHidden else { return }
    for _ in 0..<hideCount { CGDisplayShowCursor(CGMainDisplayID()) }
    hideCount = 0
    cursorHidden = false
}

// A real mouse or trackpad moved the pointer away from where touchmouse left it: show it again.
Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
    guard cursorHidden, Date().timeIntervalSince(lastTouchTime) > 0.3,
          let cur = CGEvent(source: nil)?.location else { return }
    if hypot(cur.x - lastPosted.x, cur.y - lastPosted.y) > 4 { showPointer() }
}

// MARK: scrolling with trackpad phases

enum ScrollPhase: Int64 { case none = 0, began = 1, changed = 2, ended = 4 }
enum MomentumPhase: Int64 { case none = 0, begin = 1, going = 2, end = 3 }

func emitScroll(_ dx: Double, _ dy: Double, phase: ScrollPhase = .changed, momentum: MomentumPhase = .none) {
    let ax = dx * scrollGain + scrollRemainder.x, ay = dy * scrollGain + scrollRemainder.y
    let ix = ax.rounded(.towardZero), iy = ay.rounded(.towardZero)
    scrollRemainder = CGPoint(x: ax - ix, y: ay - iy)
    let boundary = phase == .began || phase == .ended || momentum == .begin || momentum == .end
    guard ix != 0 || iy != 0 || boundary,
          let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                          wheel1: Int32(iy), wheel2: Int32(ix), wheel3: 0) else { return }
    e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase.rawValue)
    e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum.rawValue)
    e.post(tap: .cghidEventTap)
}

func stopMomentum() {
    guard let t = momentumTimer else { return }
    t.invalidate()
    momentumTimer = nil
    emitScroll(0, 0, phase: .none, momentum: .end)
}

func startMomentum() {
    stopMomentum()
    guard hypot(scrollVelocity.x, scrollVelocity.y) > 150 else { return }
    var first = true
    var last = Date()
    momentumTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120, repeats: true) { _ in
        // Decay by elapsed time, so a late timer tick does not shorten the glide.
        let now = Date(), dt = min(now.timeIntervalSince(last), 0.05)
        last = now
        let k = exp(-dt / glideTime)
        // Distance covered this tick is the integral of the decaying speed.
        let move = glideTime * (1 - k)
        let step = CGPoint(x: scrollVelocity.x * move, y: scrollVelocity.y * move)
        scrollVelocity = CGPoint(x: scrollVelocity.x * k, y: scrollVelocity.y * k)
        if hypot(scrollVelocity.x, scrollVelocity.y) < 15 { stopMomentum(); return }
        emitScroll(step.x, step.y, phase: .none, momentum: first ? .begin : .going)
        first = false
    }
}

func beginScroll(at p: CGPoint) {
    cancelLongPress()
    stopMomentum()
    scrollRemainder = .zero
    scrollVelocity = .zero
    lastScrollTime = Date()
    scrollTotal = .zero
    scrollHistory = [(lastScrollTime, .zero)]
    post(.mouseMoved, p)                  // scroll events go to whatever is under the pointer
    emitScroll(0, 0, phase: .began)
}

func scrollStep(_ rawDx: Double, _ rawDy: Double) {
    let dx = rawDx * scrollDirection, dy = rawDy * scrollDirection
    let now = Date()
    lastScrollTime = now
    scrollTotal = CGPoint(x: scrollTotal.x + dx, y: scrollTotal.y + dy)
    scrollHistory.append((now, scrollTotal))
    scrollHistory.removeAll { now.timeIntervalSince($0.t) > 0.25 }
    emitScroll(dx, dy)
}

// Speed over the last flickWindow seconds of movement, not just the final report: a finger
// slows as it lifts, and one jittery report must not set the whole glide.
func flickVelocity() -> CGPoint {
    let now = Date()
    guard let newest = scrollHistory.last, now.timeIntervalSince(newest.t) < flickWindow else { return .zero }
    let oldest = scrollHistory.first { newest.t.timeIntervalSince($0.t) <= flickWindow } ?? newest
    let dt = newest.t.timeIntervalSince(oldest.t)
    guard dt > 0.015 else { return .zero }
    return CGPoint(x: (newest.p.x - oldest.p.x) / dt, y: (newest.p.y - oldest.p.y) / dt)
}

func endScroll(momentum: Bool = true) {
    emitScroll(0, 0, phase: .ended)
    scrollVelocity = momentum ? flickVelocity() : .zero
    startMomentum()
}

// MARK: pinch to zoom (private CoreGraphics gesture events, as the trackpad sends them)

func field(_ n: UInt32) -> CGEventField { unsafeBitCast(n, to: CGEventField.self) }
let gestureEventType: UInt32 = 29        // kCGSEventGesture
let hidZoom: Int64 = 8, hidGestureStarted: Int64 = 61, hidGestureEnded: Int64 = 62

func gesture(_ hidType: Int64, phase: Int64 = 0, zoom: Double? = nil, at p: CGPoint) {
    guard let e = CGEvent(source: nil) else { return }
    e.type = unsafeBitCast(gestureEventType, to: CGEventType.self)
    e.setIntegerValueField(field(55), value: Int64(gestureEventType))   // kCGSEventTypeField
    e.setIntegerValueField(field(110), value: hidType)                  // kCGEventGestureHIDType
    if let z = zoom {
        e.setDoubleValueField(field(113), value: z)                     // kCGEventGestureZoomValue
        e.setIntegerValueField(field(132), value: phase)                // kCGEventGesturePhase: 1 began, 2 changed, 4 ended
    }
    e.location = p
    e.post(tap: .cghidEventTap)
}

func endPinch() {
    gesture(hidZoom, phase: 4, zoom: 0, at: lastCentroid)
    gesture(hidGestureEnded, at: lastCentroid)
}

// MARK: gesture state machine

func beginMulti(_ fingers: [Contact]) {
    cancelLongPress()
    if fingers.count >= 3 {
        swipeStart = centroid(fingers)
        swipeFingers = fingers.count
        swipeFired = false
        mode = .swiping
    } else {
        twoStartTime = Date()
        twoStartCentroid = centroid(fingers)
        twoStartSpread = spread(fingers)
        lastCentroid = twoStartCentroid
        lastSpread = twoStartSpread
        post(.mouseMoved, twoStartCentroid)   // scrolls and zooms go to whatever is under the pointer
        mode = .twoFinger
    }
}

func swipeStep(_ fingers: [Contact]) {
    guard !swipeFired else { return }
    let c = centroid(fingers)
    if fingers.count != swipeFingers {        // a finger landed or lifted: the centroid jumped
        swipeStart = c
        swipeFingers = fingers.count
        return
    }
    let dx = c.x - swipeStart.x, dy = c.y - swipeStart.y
    guard max(abs(dx), abs(dy)) > swipeThreshold else { return }
    swipeFired = true
    // Control + arrow: the system shortcuts for Mission Control, App Exposé and switching desktops.
    let key: CGKeyCode = abs(dx) > abs(dy) ? (dx < 0 ? 124 : 123) : (dy < 0 ? 126 : 125)
    pressKey(key, flags: [.maskControl, .maskSecondaryFn, .maskNumericPad])
}

func update() {
    let down = contacts.filter { $0.value.tip }
    let fingers = down.map(\.value)
    if !fingers.isEmpty {
        stopMomentum()
        if mode == .idle, let cur = CGEvent(source: nil)?.location { lastPosted = cur }
        lastTouchTime = Date()
        hidePointer()
    } else if cursorHidden {
        // A tap brings an app to the front just after the finger lifts, which can show the pointer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { if cursorHidden { hidePointer(force: true) } }
    }

    switch mode {
    case .idle:
        if fingers.count >= 2 {
            beginMulti(fingers)
        } else if let (key, c) = down.first {
            primaryKey = key
            startPoint = point(c)
            lastPoint = startPoint
            mode = .pending
            holdRing.begin(at: startPoint, holdTime: longPressDelay)
            longPressTimer = Timer.scheduledTimer(withTimeInterval: longPressDelay, repeats: false) { _ in
                longPressTimer = nil
                guard mode == .pending else { return }
                mode = .held
                holdRing.complete()
            }
        }
    case .pending:
        if fingers.count >= 2 {
            beginMulti(fingers)
        } else if fingers.isEmpty {
            cancelLongPress()
            let p = startPoint
            if Date().timeIntervalSince(lastTapTime) < 0.4,
               hypot(p.x - lastTapPoint.x, p.y - lastTapPoint.y) < 30 {
                clickCount += 1
            } else {
                clickCount = 1
            }
            post(.leftMouseDown, p, clicks: clickCount)
            post(.leftMouseUp, p, clicks: clickCount)
            lastTapTime = Date()
            lastTapPoint = p
            mode = .idle
        } else if let c = contacts[primaryKey], c.tip {
            let p = point(c)
            if hypot(p.x - startPoint.x, p.y - startPoint.y) > dragThreshold {
                clickCount = 1
                beginScroll(at: startPoint)
                mode = .panning
                lastPoint = startPoint
                scrollStep(p.x - lastPoint.x, p.y - lastPoint.y)
                lastPoint = p
            }
        }
    case .held:
        if fingers.count >= 2 {
            holdRing.cancel()
            beginMulti(fingers)
        } else if fingers.isEmpty {
            holdRing.fire()
            post(.rightMouseDown, startPoint, button: .right)
            post(.rightMouseUp, startPoint, button: .right)
            mode = .idle
        } else if let c = contacts[primaryKey], c.tip {
            let p = point(c)
            if hypot(p.x - startPoint.x, p.y - startPoint.y) > dragThreshold {
                holdRing.cancel()
                clickCount = 1
                post(.leftMouseDown, startPoint)
                post(.leftMouseDragged, p)
                lastPoint = p
                mode = .dragging
            }
        }
    case .panning:
        if fingers.count >= 2 {
            endScroll(momentum: false)
            beginMulti(fingers)
        } else if let c = contacts[primaryKey], c.tip {
            let p = point(c)
            scrollStep(p.x - lastPoint.x, p.y - lastPoint.y)
            lastPoint = p
        } else {
            endScroll()
            mode = fingers.isEmpty ? .idle : .consumed
        }
    case .dragging:
        if let c = contacts[primaryKey], c.tip {
            lastPoint = point(c)
            post(.leftMouseDragged, lastPoint)
        } else {
            post(.leftMouseUp, lastPoint)
            mode = fingers.isEmpty ? .idle : .consumed
        }
    case .twoFinger:
        if fingers.count >= 3 {
            beginMulti(fingers)
        } else if fingers.count < 2 {
            if Date().timeIntervalSince(twoStartTime) < twoFingerTapTime {
                post(.rightMouseDown, twoStartCentroid, button: .right)
                post(.rightMouseUp, twoStartCentroid, button: .right)
            }
            mode = fingers.isEmpty ? .idle : .consumed
        } else {
            let c = centroid(fingers), s = spread(fingers)
            let moved = hypot(c.x - twoStartCentroid.x, c.y - twoStartCentroid.y)
            let grew = abs(s - twoStartSpread)
            if grew > pinchThreshold && grew > moved && twoStartSpread > 1 {
                gesture(hidGestureStarted, at: c)
                gesture(hidZoom, phase: 1, zoom: s / twoStartSpread - 1, at: c)
                lastCentroid = c
                lastSpread = s
                mode = .pinching
            } else if moved > dragThreshold {
                beginScroll(at: twoStartCentroid)
                scrollStep(c.x - twoStartCentroid.x, c.y - twoStartCentroid.y)
                lastCentroid = c
                mode = .scrolling
            }
        }
    case .scrolling:
        if fingers.count >= 3 {
            endScroll(momentum: false)
            beginMulti(fingers)
        } else if fingers.count == 2 {
            let c = centroid(fingers)
            scrollStep(c.x - lastCentroid.x, c.y - lastCentroid.y)
            lastCentroid = c
        } else {
            endScroll()
            mode = fingers.isEmpty ? .idle : .consumed
        }
    case .pinching:
        if fingers.count == 2 {
            let c = centroid(fingers), s = spread(fingers)
            if lastSpread > 1, s != lastSpread { gesture(hidZoom, phase: 2, zoom: s / lastSpread - 1, at: c) }
            lastCentroid = c
            lastSpread = s
        } else {
            endPinch()
            mode = fingers.isEmpty ? .idle : .consumed
        }
    case .swiping:
        if fingers.isEmpty { mode = .idle } else if fingers.count >= 3 { swipeStep(fingers) }
    case .consumed:
        if fingers.isEmpty { mode = .idle }
    }
}

let callback: IOHIDValueCallback = { _, _, _, value in
    let el = IOHIDValueGetElement(value)
    let page = IOHIDElementGetUsagePage(el)
    let usage = IOHIDElementGetUsage(el)
    let v = IOHIDValueGetIntegerValue(value)
    let lo = IOHIDElementGetLogicalMin(el)
    let hi = IOHIDElementGetLogicalMax(el)
    let key = IOHIDElementGetParent(el).map { Int(bitPattern: Unmanaged.passUnretained($0).toOpaque()) } ?? 0

    if probe {
        print(String(format: "page=0x%02x usage=0x%02x value=%d  (range %d...%d) finger=%x",
                     page, usage, v, lo, hi, key & 0xffff))
        return
    }

    var c = contacts[key] ?? Contact()
    switch (page, usage) {
    case (0x01, 0x30):                       // X
        c.x = hi > lo ? min(max(Double(v - lo) / Double(hi - lo), 0), 1) : 0
        contacts[key] = c
    case (0x01, 0x31):                       // Y: last coordinate in a report, so press/drag here
        c.y = hi > lo ? min(max(Double(v - lo) / Double(hi - lo), 0), 1) : 0
        contacts[key] = c
        update()
    case (0x0d, 0x42):                       // Tip Switch
        let was = c.tip
        c.tip = v != 0
        contacts[key] = c
        if was && !c.tip { update() }   // release
    default:
        break
    }
}

if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
    print("Requesting Input Monitoring permission (approve the prompt, then re-run if no events arrive)...")
    IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
}

let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(manager, [kIOHIDDeviceUsagePageKey: 0x0d, kIOHIDDeviceUsageKey: 0x04] as CFDictionary)
IOHIDManagerRegisterInputValueCallback(manager, callback, nil)

// Many controllers stay silent until the host sets the Device Mode feature (0x0D/0x52)
// to 2 = multi-input, which Windows does automatically.
var touchDevices: [IOHIDDevice] = []
func describe(_ device: IOHIDDevice) -> String {
    let name = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "touchscreen"
    let vid = IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? Int ?? 0
    let pid = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int ?? 0
    return "\(name) (\(String(format: "%04x:%04x", vid, pid)))"
}
func enableTouchMode(_ device: IOHIDDevice) {
    let match = [kIOHIDElementUsagePageKey: 0x0d, kIOHIDElementUsageKey: 0x52] as CFDictionary
    let modes = (IOHIDDeviceCopyMatchingElements(device, match, 0) as? [IOHIDElement] ?? [])
        .filter { IOHIDElementGetType($0) == kIOHIDElementTypeFeature }
    guard !modes.isEmpty else {
        print("\(describe(device)): no Device Mode feature, assuming touch is already on.")
        return
    }
    for el in modes {
        let value = IOHIDValueCreateWithIntegerValue(kCFAllocatorDefault, el, 0, 2)
        let r = IOHIDDeviceSetValue(device, el, value)
        print(r == kIOReturnSuccess ? "\(describe(device)): touch enabled."
                                    : "\(describe(device)): failed to enable touch (0x\(String(r, radix: 16))).")
    }
}
let deviceAdded: IOHIDDeviceCallback = { _, _, _, device in
    touchDevices.append(device)
    enableTouchMode(device)
}
let deviceRemoved: IOHIDDeviceCallback = { _, _, _, device in
    touchDevices.removeAll { $0 == device }
    print("\(describe(device)): disconnected.")
}
NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
    // The monitor may have dropped its mode while asleep.
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
        touchDevices.forEach(enableTouchMode)
        // Logged so a misplaced hold ring after wake can be traced to stale screen info.
        print("Woke: screens \(NSScreen.screens.map(\.frame)), main display \(CGDisplayBounds(CGMainDisplayID()))")
    }
}
IOHIDManagerRegisterDeviceMatchingCallback(manager, deviceAdded, nil)
IOHIDManagerRegisterDeviceRemovalCallback(manager, deviceRemoved, nil)
IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
let openResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
guard openResult == kIOReturnSuccess else {
    print("IOHIDManagerOpen failed (0x\(String(openResult, radix: 16))). Grant Input Monitoring to this terminal in System Settings > Privacy & Security.")
    exit(1)
}

if !probe && !AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) {
    print("Warning: Accessibility permission not granted; clicks will not be posted. Enable it for this terminal in System Settings > Privacy & Security > Accessibility.")
}
if (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> ?? []).isEmpty { print("No touchscreen found yet; waiting for one to be connected...") }
print(probe ? "Probing touch input. Touch the screen (Ctrl-C to stop)..."
            : "Running on display [\(displayIndex)]. Ctrl-C to stop.")
// NSApplication's loop (not a bare CFRunLoopRun) keeps AppKit's screen list current after
// sleep and display changes, which the hold ring's window placement relies on.
NSApplication.shared.run()

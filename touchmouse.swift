// touchmouse: make any HID touchscreen behave like a touch Mac.
// The touchscreen is found automatically (HID Digitizer page, Touch Screen usage).
//
//   touchmouse --displays           list displays and their indexes
//   touchmouse --probe              print raw HID element values while you touch
//   touchmouse [--display N] [--invert-scroll] [--scroll-speed X] [--glide S] [--show-cursor] [--no-hold-ring] [--draw] [--show-touches]
//       tap = click, double-tap = double-click, drag = scroll, hold then drag = drag,
//       hold = right-click, two-finger tap = right-click, two-finger drag = scroll,
//       pinch = zoom, three-finger swipe = Mission Control / App Exposé / switch desktop.
//       The pointer hides while you touch and comes back when the mouse moves
//       (--show-cursor keeps it visible). A ring fills around a held finger
//       (--no-hold-ring turns it off). --glide S sets how long a flick coasts
//       (seconds for the speed to fall to about a third; default 0.65).
//       --draw starts in Drawing Mode: one-finger drag draws (mouse drag) instead of scrolling.
//       --show-touches draws a circle under each finger (for screen recordings and presenting).
//
// As touchmouse.app it lives in the menu bar, with a Settings window for the options above
// and for the two permissions it needs: Input Monitoring and Accessibility.
// Run from Terminal, the options override the saved settings for that run.

import Cocoa
import IOKit.hid
import ServiceManagement

let touchmouseVersion = "1.7.0"
let args = CommandLine.arguments
let probe = args.contains("--probe")
let isApp = Bundle.main.bundlePath.hasSuffix(".app") && !probe && !args.contains("--displays")
if isApp {   // no terminal to print to: keep a log where Console.app finds it
    let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
    try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
    freopen(logs.appendingPathComponent("touchmouse.log").path, "a", stdout)
}
setvbuf(stdout, nil, _IONBF, 0)

// MARK: settings (saved by the Settings window; command-line options win for one run)

let defaults = UserDefaults.standard
func argValue(_ name: String) -> Double? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count, let v = Double(args[i + 1]), v > 0 else { return nil }
    return v
}
func savedDouble(_ key: String, _ fallback: Double) -> Double { defaults.object(forKey: key) as? Double ?? fallback }
func savedBool(_ key: String, _ fallback: Bool) -> Bool { defaults.object(forKey: key) as? Bool ?? fallback }

var scrollGain = argValue("--scroll-speed") ?? savedDouble("scrollSpeed", 1.0)   // 1.0 = finger speed
var glideTime = argValue("--glide") ?? savedDouble("glide", 0.65)                // momentum time constant, s
var scrollDirection = args.contains("--invert-scroll") || savedBool("invertScroll", false) ? -1.0 : 1.0
var hideCursorWhileTouching = !args.contains("--show-cursor") && savedBool("hidePointer", true)
var showHoldRing = !args.contains("--no-hold-ring") && savedBool("holdRing", true)
var showTouches = args.contains("--show-touches") || savedBool("showTouches", false)  // a circle under each finger
var paused = false                    // menu bar: Pause touch
var drawing = args.contains("--draw")  // menu bar: Drawing Mode (one finger draws instead of scrolling)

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

// --display N picks a display by index; otherwise touches map to the main display,
// looked up live so a display change or wake needs no restart.
let fixedDisplay: Int? = args.firstIndex(of: "--display").flatMap { i in i + 1 < args.count ? Int(args[i + 1]) : nil }
if let n = fixedDisplay, n >= activeDisplays().count { print("no display with index \(n)"); exit(1) }
func touchDisplay() -> CGDirectDisplayID {
    if let n = fixedDisplay { let d = activeDisplays(); if n < d.count { return d[n] } }
    return CGMainDisplayID()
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
// Drawing Mode: one finger presses the mouse button straight away and drags it (a pen for
// sketching apps); a tap is still a click, and two- and three-finger gestures still work.
enum Mode { case idle, pending, held, panning, dragging, inking, twoFinger, scrolling, pinching, swiping, consumed }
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
let flickWindow = 0.08            // seconds of movement before lift-off that set the flick speed
let pinchThreshold = 15.0         // change in finger spread (points) that makes two fingers a pinch
let swipeThreshold = 80.0         // points three fingers must travel to trigger a swipe
let twoFingerTapTime = 0.35       // seconds
let inkThreshold = 3.0            // points a drawing finger moves before the pen goes down
let inkDelay = 0.08               // ...or seconds it rests; till then a second finger makes it a gesture
var inkTimer: Timer?

func point(_ c: Contact) -> CGPoint {
    let b = CGDisplayBounds(touchDisplay())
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

// Timers the gestures rely on run in common modes too, so they keep firing while a menu is open.
@discardableResult
func touchTimer(withTimeInterval t: TimeInterval, repeats: Bool, block: @escaping (Timer) -> Void) -> Timer {
    let timer = Timer(timeInterval: t, repeats: repeats, block: block)
    RunLoop.main.add(timer, forMode: .common)
    return timer
}

// MARK: press-and-hold ring
// A glass disc appears under a held finger and a ring of light fills around it, pulses
// when the hold counts as a right-click, and bursts outward when the right-click fires.
// macOS 26 and later get Liquid Glass; older versions a frosted-blur disc.
// --no-hold-ring turns it off.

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
        appearTimer = touchTimer(withTimeInterval: ringAppearDelay, repeats: false) { [self] _ in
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

// MARK: show touches
// A soft circle under every finger on the screen, like iPhone's Show Touches, so screen
// recordings and audiences can see where you touch. One click-through window covers the
// touch display and holds a layer per finger; moving layers keeps up with the finger,
// where moving windows lags behind.

let touchDotDiameter: CGFloat = 44

final class TouchDots {
    var window: NSWindow?
    var dots: [Int: CALayer] = [:]
    var displayBounds = CGRect.zero

    func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)))
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        let root = NSView()
        root.wantsLayer = true
        w.contentView = root
        return w
    }

    func makeDot() -> CALayer {
        let d = CALayer()
        d.bounds = CGRect(x: 0, y: 0, width: touchDotDiameter, height: touchDotDiameter)
        d.cornerRadius = touchDotDiameter / 2
        d.backgroundColor = NSColor.white.withAlphaComponent(0.4).cgColor
        d.borderColor = NSColor.white.withAlphaComponent(0.95).cgColor
        d.borderWidth = 2.5
        d.shadowColor = NSColor.black.cgColor   // shows on white pages as well as dark ones
        d.shadowOpacity = 0.45
        d.shadowRadius = 4
        d.shadowOffset = .zero
        return d
    }

    // Cover the touch display; looked up each time, so display changes and wake need nothing.
    func coverDisplay(_ w: NSWindow) {
        let b = CGDisplayBounds(touchDisplay())
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        if b != displayBounds || !w.isVisible {
            displayBounds = b
            w.setFrame(NSRect(x: b.origin.x, y: primaryHeight - b.origin.y - b.height, width: b.width, height: b.height),
                       display: false)
        }
    }

    // Match the circles to the fingers now on the screen.
    func sync() {
        let down = showTouches ? contacts.filter { $0.value.tip } : [:]
        if down.isEmpty && dots.isEmpty { return }
        let w = window ?? makeWindow()
        window = w
        CATransaction.begin()
        CATransaction.setDisableActions(true)    // follow the finger without lag
        if !down.isEmpty { coverDisplay(w) }
        for (key, c) in down {
            let dot = dots[key] ?? {
                let d = makeDot()
                w.contentView!.layer!.addSublayer(d)
                dots[key] = d
                return d
            }()
            let p = point(c)
            dot.position = CGPoint(x: p.x - displayBounds.origin.x, y: displayBounds.height - (p.y - displayBounds.origin.y))
        }
        CATransaction.commit()
        if !down.isEmpty && !w.isVisible { w.orderFrontRegardless() }
        for (key, dot) in dots where down[key] == nil {   // lifted: fade and grow a little
            dots[key] = nil
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.2)
            CATransaction.setCompletionBlock { dot.removeFromSuperlayer() }
            dot.opacity = 0
            dot.transform = CATransform3DMakeScale(1.25, 1.25, 1)
            CATransaction.commit()
        }
        if down.isEmpty {                         // all lifted: take the window away after the fade
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [self] in
                if dots.isEmpty { window?.orderOut(nil) }
            }
        }
    }
}
let touchDots = TouchDots()

func setShowTouches(_ on: Bool) {
    showTouches = on
    defaults.set(on, forKey: "showTouches")
    touchDots.sync()
    print("Show Touches \(on ? "on" : "off")")
}

func cancelInk() {
    inkTimer?.invalidate()
    inkTimer = nil
}

// Drawing Mode: the pen goes down where the finger first touched.
func startInk() {
    // A slower tap also comes this way, so count quick repeats as double-clicks here too.
    let near = hypot(startPoint.x - lastTapPoint.x, startPoint.y - lastTapPoint.y) < 30
    clickCount = Date().timeIntervalSince(lastTapTime) < 0.5 && near ? clickCount + 1 : 1
    post(.leftMouseDown, startPoint, clicks: clickCount)
    lastPoint = startPoint
    mode = .inking
}

func cancelLongPress() {
    if longPressTimer != nil { holdRing.cancel() }
    longPressTimer?.invalidate()
    longPressTimer = nil
}

// MARK: pointer hiding (the private CGS call lets a background process hide it)

var cursorHidden = false
var hideCount = 0                     // CGDisplayHideCursor calls not yet balanced by a show
var lastHide = Date.distantPast
if let mainSym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSMainConnectionID"),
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
touchTimer(withTimeInterval: 0.2, repeats: true) { _ in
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
    momentumTimer = touchTimer(withTimeInterval: 1.0 / 120, repeats: true) { _ in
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
            if drawing {
                // Wait a moment before pressing, so a second finger landing makes a gesture, not a stroke.
                inkTimer = touchTimer(withTimeInterval: inkDelay, repeats: false) { _ in
                    inkTimer = nil
                    guard mode == .pending, drawing else { return }
                    startInk()
                }
                return
            }
            holdRing.begin(at: startPoint, holdTime: longPressDelay)
            longPressTimer = touchTimer(withTimeInterval: longPressDelay, repeats: false) { _ in
                longPressTimer = nil
                guard mode == .pending else { return }
                mode = .held
                holdRing.complete()
            }
        }
    case .pending:
        if fingers.count >= 2 {
            cancelInk()
            beginMulti(fingers)
        } else if fingers.isEmpty {
            cancelInk()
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
            if inkTimer != nil {
                if hypot(p.x - startPoint.x, p.y - startPoint.y) > inkThreshold {
                    cancelInk()
                    startInk()
                    post(.leftMouseDragged, p)
                    lastPoint = p
                }
            } else if hypot(p.x - startPoint.x, p.y - startPoint.y) > dragThreshold {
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
    case .inking:
        if let c = contacts[primaryKey], c.tip {
            let p = point(c)
            if p != lastPoint { post(.leftMouseDragged, p, clicks: clickCount) }
            lastPoint = p
        } else {
            post(.leftMouseUp, lastPoint, clicks: clickCount)
            let tapped = hypot(lastPoint.x - startPoint.x, lastPoint.y - startPoint.y) < inkThreshold
            lastTapTime = tapped ? Date() : .distantPast
            lastTapPoint = startPoint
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
    if paused { return }

    var c = contacts[key] ?? Contact()
    switch (page, usage) {
    case (0x01, 0x30):                       // X
        c.x = hi > lo ? min(max(Double(v - lo) / Double(hi - lo), 0), 1) : 0
        contacts[key] = c
    case (0x01, 0x31):                       // Y: last coordinate in a report, so press/drag here
        c.y = hi > lo ? min(max(Double(v - lo) / Double(hi - lo), 0), 1) : 0
        contacts[key] = c
        update()
        touchDots.sync()
    case (0x0d, 0x42):                       // Tip Switch
        let was = c.tip
        c.tip = v != 0
        contacts[key] = c
        if was && !c.tip { update(); touchDots.sync() }   // release
    default:
        break
    }
}

if !isApp && IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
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
    settings?.refresh()
}
let deviceRemoved: IOHIDDeviceCallback = { _, _, _, device in
    touchDevices.removeAll { $0 == device }
    print("\(describe(device)): disconnected.")
    settings?.refresh()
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
// Common modes, not just the default one: while touchmouse's own menu or a slider is being
// tracked the loop runs in event-tracking mode, and touches must still arrive to use them.
IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.commonModes.rawValue)

// Without Input Monitoring the open fails. The app keeps running and tries again once the
// permission is granted (the Settings window offers a restart if macOS still refuses).
var hidOpen = false
func openHID() {
    guard !hidOpen else { return }
    let r = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    hidOpen = r == kIOReturnSuccess
    if !hidOpen { print("IOHIDManagerOpen failed (0x\(String(r, radix: 16))): Input Monitoring not granted yet.") }
}
openHID()
if !isApp {
    guard hidOpen else {
        print("Grant Input Monitoring to this terminal in System Settings > Privacy & Security.")
        exit(1)
    }
    if !probe && !AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) {
        print("Warning: Accessibility permission not granted; clicks will not be posted. Enable it for this terminal in System Settings > Privacy & Security > Accessibility.")
    }
    if touchDevices.isEmpty { print("No touchscreen found yet; waiting for one to be connected...") }
    print(probe ? "Probing touch input. Touch the screen (Ctrl-C to stop)..." : "Running. Ctrl-C to stop.")
}

// MARK: the app: menu bar item and Settings window

var settings: SettingsWindow?

func accessibilityGranted() -> Bool { AXIsProcessTrusted() }
func inputMonitoringGranted() -> Bool { IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted }
func allPermissionsGranted() -> Bool { accessibilityGranted() && inputMonitoringGranted() && hidOpen }
// macOS lets the app see the touchscreen without Input Monitoring but withholds its touches,
// and only lifts that for a process started after the permission was granted.
let inputMonitoringAtLaunch = inputMonitoringGranted()

func openPrivacyPane(_ anchor: String) {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!)
}

func relaunch() {
    let path = Bundle.main.bundlePath.replacingOccurrences(of: "'", with: "'\\''")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", "sleep 0.7; /usr/bin/open '\(path)'"]
    try? p.run()
    NSApp.terminate(nil)
}

// Ends whatever the fingers are doing, releasing a held button, so a mode change starts clean.
func resetTouch() {
    if mode == .inking || mode == .dragging { post(.leftMouseUp, lastPoint) }
    cancelInk()
    cancelLongPress()
    stopMomentum()
    contacts.removeAll()
    mode = .idle
    holdRing.cancel()
    touchDots.sync()
}

func setDrawing(_ on: Bool) {
    resetTouch()
    drawing = on
    updateStatusIcon()
    print("Drawing Mode \(on ? "on" : "off")")
}

func updateStatusIcon() {
    let icon = NSImage(systemSymbolName: drawing ? "pencil.tip" : "hand.tap",
                       accessibilityDescription: drawing ? "touchmouse (Drawing Mode)" : "touchmouse")
    icon?.isTemplate = true
    statusItem?.button?.image = icon
}

func setPaused(_ on: Bool) {
    paused = on
    if on {
        resetTouch()
        showPointer()
    }
}

// Earlier versions installed a command-line touchmouse as a LaunchAgent. Two copies would
// turn every tap into two clicks, so the app removes that one.
func removeOldLaunchAgent() {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let plist = home.appendingPathComponent("Library/LaunchAgents/com.touchmouse.plist")
    guard FileManager.default.fileExists(atPath: plist.path) else { return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = ["bootout", "gui/\(getuid())/com.touchmouse"]
    try? p.run()
    p.waitUntilExit()
    try? FileManager.default.removeItem(at: plist)
    try? FileManager.default.removeItem(at: home.appendingPathComponent("Library/Application Support/touchmouse"))
    print("Removed the old command-line LaunchAgent com.touchmouse.")
}

final class SettingsWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    let axStatus = NSTextField(labelWithString: ""), imStatus = NSTextField(labelWithString: "")
    let axButton = NSButton(), imButton = NSButton()
    let restartNote = NSTextField(wrappingLabelWithString:
        "Input Monitoring is now on. macOS applies it after touchmouse restarts.")
    let restartButton = NSButton(title: "Restart touchmouse", target: nil, action: nil)
    let deviceLabel = NSTextField(labelWithString: "")
    let speedLabel = NSTextField(labelWithString: ""), glideLabel = NSTextField(labelWithString: "")
    let loginBox = NSButton(checkboxWithTitle: "Open touchmouse at login", target: nil, action: nil)
    let touchesBox = NSButton(checkboxWithTitle: "Show a circle under each finger (for recordings and presenting)",
                              target: nil, action: nil)
    var pollTimer: Timer?

    override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 10),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "touchmouse"
        window.isReleasedWhenClosed = false
        window.delegate = self

        func separator() -> NSBox {
            let b = NSBox()
            b.boxType = .separator
            return b
        }
        func fixed(_ s: String) -> NSTextField {
            let t = NSTextField(labelWithString: s)
            t.widthAnchor.constraint(equalToConstant: 46).isActive = true
            return t
        }
        func header(_ s: String) -> NSTextField {
            let t = NSTextField(labelWithString: s)
            t.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
            return t
        }
        func note(_ s: String) -> NSTextField {
            let t = NSTextField(wrappingLabelWithString: s)
            t.textColor = .secondaryLabelColor
            t.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            return t
        }
        func row(_ views: [NSView]) -> NSStackView {
            let r = NSStackView(views: views)
            r.orientation = .horizontal
            r.alignment = .firstBaseline
            r.spacing = 8
            return r
        }
        func check(_ title: String, _ on: Bool, _ action: Selector) -> NSButton {
            let b = NSButton(checkboxWithTitle: title, target: self, action: action)
            b.state = on ? .on : .off
            return b
        }
        func slider(_ value: Double, _ lo: Double, _ hi: Double, _ action: Selector) -> NSSlider {
            let s = NSSlider(value: value, minValue: lo, maxValue: hi, target: self, action: action)
            s.widthAnchor.constraint(equalToConstant: 220).isActive = true
            return s
        }
        func permissionRow(_ name: String, _ why: String, _ status: NSTextField, _ button: NSButton, _ action: Selector) -> NSView {
            button.title = "Open Settings…"
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
            let title = NSTextField(labelWithString: name)
            title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
            let text = NSStackView(views: [row([title, status]), note(why)])
            text.orientation = .vertical
            text.alignment = .leading
            text.spacing = 2
            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let r = NSStackView(views: [text, spacer, button])
            r.alignment = .centerY
            return r
        }

        loginBox.target = self
        touchesBox.target = self
        touchesBox.action = #selector(touchesChanged)
        loginBox.action = #selector(loginChanged)
        restartButton.target = self
        restartButton.action = #selector(restart)
        restartButton.bezelStyle = .rounded
        restartNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        let views: [NSView] = [
            header("Permissions"),
            note("Add touchmouse in each list and switch it on. This is only needed once."),
            permissionRow("Input Monitoring", "Lets touchmouse read the touchscreen.", imStatus, imButton, #selector(openInputMonitoring)),
            permissionRow("Accessibility", "Lets touchmouse click, scroll and zoom.", axStatus, axButton, #selector(openAccessibility)),
            restartNote, restartButton,
            deviceLabel,
            separator(),
            header("Scrolling"),
            row([fixed("Speed"), slider(scrollGain, 0.25, 3, #selector(speedChanged)), speedLabel]),
            row([fixed("Glide"), slider(glideTime, 0.2, 1.5, #selector(glideChanged)), glideLabel]),
            note("Speed: how far the page moves for each finger movement (1× follows the finger). Glide: how long a flick keeps coasting."),
            check("Reverse scroll direction", scrollDirection < 0, #selector(invertChanged)),
            separator(),
            header("Touch"),
            check("Show a ring under a held finger", showHoldRing, #selector(ringChanged)),
            check("Hide the pointer while touching", hideCursorWhileTouching, #selector(hideChanged)),
            touchesBox,
            loginBox,
            note("touchmouse \(touchmouseVersion) · Hold 0.6 s for right-click; two fingers scroll and pinch; three fingers switch spaces."),
        ]
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 22, bottom: 20, right: 22)
        for v in views where v is NSBox || v.className == "NSStackView" {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -44).isActive = true
        }
        for v in views where (v as? NSTextField)?.cell?.wraps == true {
            (v as! NSTextField).preferredMaxLayoutWidth = 416
        }
        stack.setCustomSpacing(18, after: deviceLabel)
        window.contentView = stack
        stack.widthAnchor.constraint(equalToConstant: 460).isActive = true
        speedChanged(nil)
        glideChanged(nil)
        refresh()
    }

    func show() {
        refresh()
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // Permissions are granted in System Settings: watch for them while the window is open.
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
    }

    func windowWillClose(_ notification: Notification) {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    func refresh() {
        if inputMonitoringGranted() { openHID() }
        let im = inputMonitoringGranted(), ax = accessibilityGranted()
        for (label, ok) in [(imStatus, im), (axStatus, ax)] {
            label.stringValue = ok ? "✓ On" : "Needed"
            label.textColor = ok ? .systemGreen : .systemOrange
        }
        imButton.isHidden = im
        axButton.isHidden = ax
        restartNote.isHidden = !im || (inputMonitoringAtLaunch && hidOpen)
        restartButton.isHidden = restartNote.isHidden
        let names = Set(touchDevices.map { IOHIDDeviceGetProperty($0, kIOHIDProductKey as CFString) as? String ?? "Touchscreen" })
        deviceLabel.stringValue = !hidOpen ? "" : names.isEmpty ? "No touchscreen found. Connect its USB cable."
                                                               : "\(names.sorted().joined(separator: ", ")) connected."
        deviceLabel.isHidden = deviceLabel.stringValue.isEmpty
        loginBox.state = SMAppService.mainApp.status == .enabled ? .on : .off
        touchesBox.state = showTouches ? .on : .off
        statusItem?.button?.appearsDisabled = paused || !allPermissionsGranted()
    }

    @objc func openInputMonitoring() {
        IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)      // adds touchmouse to the list
        openPrivacyPane("Privacy_ListenEvent")
    }
    @objc func openAccessibility() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): false] as CFDictionary)
        openPrivacyPane("Privacy_Accessibility")
    }
    @objc func restart() { relaunch() }

    @objc func speedChanged(_ s: NSSlider?) {
        if let s { scrollGain = (s.doubleValue * 4).rounded() / 4; defaults.set(scrollGain, forKey: "scrollSpeed") }
        speedLabel.stringValue = String(format: "%.2g×", scrollGain)
    }
    @objc func glideChanged(_ s: NSSlider?) {
        if let s { glideTime = (s.doubleValue * 20).rounded() / 20; defaults.set(glideTime, forKey: "glide") }
        glideLabel.stringValue = String(format: "%.2f s", glideTime)
    }
    @objc func invertChanged(_ b: NSButton) {
        scrollDirection = b.state == .on ? -1 : 1
        defaults.set(b.state == .on, forKey: "invertScroll")
    }
    @objc func touchesChanged(_ b: NSButton) { setShowTouches(b.state == .on) }
    @objc func ringChanged(_ b: NSButton) {
        showHoldRing = b.state == .on
        defaults.set(showHoldRing, forKey: "holdRing")
    }
    @objc func hideChanged(_ b: NSButton) {
        hideCursorWhileTouching = b.state == .on
        if !hideCursorWhileTouching { showPointer() }
        defaults.set(hideCursorWhileTouching, forKey: "hidePointer")
    }
    @objc func loginChanged(_ b: NSButton) {
        do {
            if b.state == .on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            print("Login item: \(error.localizedDescription)")
            b.state = SMAppService.mainApp.status == .enabled ? .on : .off
        }
    }
}

var statusItem: NSStatusItem?

final class MenuController: NSObject, NSMenuDelegate {
    let menu = NSMenu()
    let state = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let pause = NSMenuItem(title: "Pause Touch", action: #selector(togglePause), keyEquivalent: "")
    let draw = NSMenuItem(title: "Drawing Mode", action: #selector(toggleDrawing), keyEquivalent: "")
    let touches = NSMenuItem(title: "Show Touches", action: #selector(toggleShowTouches), keyEquivalent: "")

    override init() {
        super.init()
        menu.delegate = self
        menu.addItem(NSMenuItem(title: "touchmouse \(touchmouseVersion)", action: nil, keyEquivalent: ""))
        menu.addItem(state)
        menu.addItem(.separator())
        draw.target = self
        draw.toolTip = "One finger draws (presses and drags) instead of scrolling"
        menu.addItem(draw)
        touches.target = self
        touches.toolTip = "A circle under each finger, for screen recordings and presenting"
        menu.addItem(touches)
        pause.target = self
        menu.addItem(pause)
        let s = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        s.target = self
        menu.addItem(s)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit touchmouse", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        for i in menu.items where i.action == nil { i.isEnabled = false }
        menu.autoenablesItems = false
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        state.title = !allPermissionsGranted() ? "Permissions needed: open Settings"
                    : paused ? "Paused"
                    : touchDevices.isEmpty ? "No touchscreen connected"
                    : drawing ? "Drawing Mode: one finger draws" : "Touchscreen active"
        pause.state = paused ? .on : .off
        draw.state = drawing ? .on : .off
        touches.state = showTouches ? .on : .off
    }

    @objc func toggleShowTouches() {
        setShowTouches(!showTouches)
        settings?.refresh()
    }

    @objc func toggleDrawing() { setDrawing(!drawing) }

    @objc func togglePause() {
        setPaused(!paused)
        settings?.refresh()
    }
    @objc func openSettings() { settings?.show() }
}

var menuController: MenuController?

// Opening the app from Finder or Spotlight while it runs sends it a reopen: show Settings.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        settings?.show()
        return false
    }
}
let appDelegate = AppDelegate()

if isApp {
    // One copy only: a second launch (Finder, Spotlight) just opens the running copy's Settings.
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
        .filter { $0.processIdentifier != getpid() }
    if let other = others.first {
        DistributedNotificationCenter.default().postNotificationName(.init("com.touchmouse.showSettings"), object: nil,
                                                                      deliverImmediately: true)
        other.activate()
        exit(0)
    }
    DistributedNotificationCenter.default().addObserver(forName: .init("com.touchmouse.showSettings"), object: nil, queue: .main) { _ in
        settings?.show()
    }
    NSApplication.shared.delegate = appDelegate
    print("touchmouse \(touchmouseVersion) started \(Date())")
    removeOldLaunchAgent()

    menuController = MenuController()
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    updateStatusIcon()
    statusItem?.menu = menuController?.menu
    // First launch: start at login by default, and show the window that walks through permissions.
    if !defaults.bool(forKey: "launchedBefore") {
        defaults.set(true, forKey: "launchedBefore")
        do { try SMAppService.mainApp.register() } catch { print("Login item: \(error.localizedDescription)") }
    }
    settings = SettingsWindow()
    if !allPermissionsGranted() || !defaults.bool(forKey: "setupShown") {
        defaults.set(true, forKey: "setupShown")
        settings?.show()
    }
    // A quiet check also notices permissions granted while the window is closed.
    Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
        if inputMonitoringGranted() && !hidOpen { openHID() }
        statusItem?.button?.appearsDisabled = paused || !allPermissionsGranted()
    }
}

// NSApplication's loop (not a bare CFRunLoopRun) keeps AppKit's screen list current after
// sleep and display changes, which the hold ring's window placement relies on.
NSApplication.shared.run()

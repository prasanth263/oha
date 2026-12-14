import AppKit
import CoreGraphics

/// Watches the right Command key and reports three gestures: tap, double-tap, hold.
/// It never blocks or alters key events, and it only checks *whether*
/// another key was pressed while right Command was down, never which one.
final class HotKey {
    var onTap: (() -> Void)?
    var onDoubleTap: (() -> Void)?
    var onHold: (() -> Void)?

    private static let rightCommand: Int64 = 54
    private let tapWindow = 0.40       // max press length that counts as a tap
    private let holdTime = 0.55        // press length that counts as a hold
    private let doubleWindow = 0.35    // max gap between taps of a double-tap

    private var tap: CFMachPort?
    private var isDown = false
    private var clean = false
    private var holdFired = false
    private var downAt = 0.0
    private var lastTapAt = 0.0
    private var holdTimer: Timer?

    var isInstalled: Bool { tap != nil }

    @discardableResult
    func install() -> Bool {
        if tap != nil { return true }
        let types: [CGEventType] = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            if let refcon {
                Unmanaged<HotKey>.fromOpaque(refcon).takeUnretainedValue().handle(type, event)
            }
            return Unmanaged.passUnretained(event)
        }
        // An active tap needs only Accessibility access; a listen-only tap needs Input Monitoring.
        // Try the active one first. Either way events pass through untouched.
        let me = Unmanaged.passUnretained(self).toOpaque()
        func create(_ options: CGEventTapOptions) -> CFMachPort? {
            CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: options,
                              eventsOfInterest: mask, callback: callback, userInfo: me)
        }
        guard let port = create(.defaultTap) ?? create(.listenOnly) else {
            Log.write("key listener: could not be installed")
            return false
        }
        Log.write("key listener: installed")
        tap = port
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return true
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        case .flagsChanged:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            guard code == Self.rightCommand else { clean = false; return }
            if !isDown && event.flags.contains(.maskCommand) {
                pressed(otherModifiers: !event.flags.intersection([.maskShift, .maskAlternate, .maskControl]).isEmpty)
            } else if isDown {
                released()
            }
        default:
            clean = false   // a key or mouse button was used with right Command: a normal shortcut
        }
    }

    private func pressed(otherModifiers: Bool) {
        isDown = true
        clean = !otherModifiers
        holdFired = false
        downAt = CACurrentMediaTime()
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: holdTime, repeats: false) { [weak self] _ in
            guard let self, self.isDown, self.clean else { return }
            self.holdFired = true
            self.lastTapAt = 0
            Log.write("gesture: hold")
            self.onHold?()
        }
    }

    private func released() {
        isDown = false
        holdTimer?.invalidate()
        let now = CACurrentMediaTime()
        guard clean, !holdFired, now - downAt < tapWindow else { return }
        if now - lastTapAt < doubleWindow {
            lastTapAt = 0
            Log.write("gesture: double-tap")
            onDoubleTap?()
        } else {
            lastTapAt = now
            Log.write("gesture: tap")
            onTap?()
        }
    }
}

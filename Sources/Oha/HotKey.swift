import AppKit
import CoreGraphics

/// Watches two modifier keys and turns them into gestures.
///
/// Read key (right Command by default): tap, double-tap, hold.
/// Dictation key (Option by default): hold to talk, or double-tap to lock and tap again to finish.
///
/// Keys pass through untouched, with one exception: Esc is swallowed while a
/// dictation is in progress, because it cancels that dictation. The monitor only
/// checks *whether* another key was pressed alongside a modifier, never which one.
final class HotKey {
    // Read aloud
    var onTap: (() -> Void)?
    var onDoubleTap: (() -> Void)?
    var onHold: (() -> Void)?
    // Dictation
    var dictationEnabled: () -> Bool = { true }
    var onDictationStart: (() -> Void)?
    var onDictationLock: (() -> Void)?
    var onDictationFinish: (() -> Void)?
    var onDictationCancel: (() -> Void)?

    var readKey = Settings.readKey
    var dictationKey = Settings.dictationKey
    /// While true (the shortcut recorder is open) no gesture fires.
    var suspended = false

    private static let escape: Int64 = 53
    private static let modifierFlags: CGEventFlags = [.maskShift, .maskAlternate, .maskControl, .maskCommand, .maskSecondaryFn]

    private func othersHeld(_ flags: CGEventFlags, besides key: ModKey) -> Bool {
        !flags.intersection(Self.modifierFlags).subtracting(key.flag).isEmpty
    }

    private let tapWindow = 0.40       // max press length that counts as a tap
    private let holdTime = 0.55        // press length that counts as a hold
    private let doubleWindow = 0.35    // max gap between taps of a double-tap
    private let dictationMinHold = 0.30   // shorter presses are not dictations

    private var tap: CFMachPort?

    // Read key state
    private var isDown = false
    private var clean = false
    private var holdFired = false
    private var downAt = 0.0
    private var lastTapAt = 0.0
    private var holdTimer: Timer?

    // Dictation key state
    private enum Dictation { case idle, holding, locked, spent }
    private var dictation: Dictation = .idle
    private var optionDown = false
    private var optionDownAt = 0.0
    private var lastOptionTapAt = 0.0

    var isInstalled: Bool { tap != nil }

    @discardableResult
    func install() -> Bool {
        if tap != nil { return true }
        let types: [CGEventType] = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            if let refcon, Unmanaged<HotKey>.fromOpaque(refcon).takeUnretainedValue().handle(type, event) {
                return nil
            }
            return Unmanaged.passUnretained(event)
        }
        // An active tap needs only Accessibility access; a listen-only tap needs Input Monitoring.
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

    /// Returns true when the event should be swallowed.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if suspended, type != .tapDisabledByTimeout, type != .tapDisabledByUserInput { return false }
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        case .flagsChanged:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            if readKey.codes.contains(code) {
                interruptDictationHold()
                if !isDown && flags.contains(readKey.flag) {
                    pressed(otherModifiers: othersHeld(flags, besides: readKey))
                } else if isDown {
                    released()
                }
            } else if dictationKey.codes.contains(code) {
                clean = false
                if !optionDown && flags.contains(dictationKey.flag) {
                    optionDown = true
                    optionPressed(alone: !othersHeld(flags, besides: dictationKey) && !isDown)
                } else if optionDown && !flags.contains(dictationKey.flag) {
                    optionDown = false
                    optionReleased()
                }
            } else {
                clean = false
                interruptDictationHold()
            }
        case .keyDown:
            clean = false
            if dictation == .holding || dictation == .locked,
               event.getIntegerValueField(.keyboardEventKeycode) == Self.escape {
                dictation = optionDown ? .spent : .idle
                Log.write("dictation: cancelled with Esc")
                onDictationCancel?()
                return true
            }
            interruptDictationHold()
        default:
            clean = false   // mouse button used with a modifier: a normal shortcut or click
            interruptDictationHold()
        }
        return false
    }

    // MARK: Read key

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

    // MARK: Dictation key

    private func optionPressed(alone: Bool) {
        switch dictation {
        case .locked:
            // Tap the key again to finish a locked dictation.
            dictation = .spent
            Log.write("dictation: finish (locked)")
            onDictationFinish?()
        case .idle where alone && dictationEnabled():
            dictation = .holding
            optionDownAt = CACurrentMediaTime()
            onDictationStart?()
        default:
            dictation = dictation == .idle ? .spent : dictation
        }
    }

    private func optionReleased() {
        let now = CACurrentMediaTime()
        switch dictation {
        case .holding:
            if now - optionDownAt >= dictationMinHold {
                dictation = .idle
                Log.write("dictation: finish (hold)")
                onDictationFinish?()
            } else if now - lastOptionTapAt < doubleWindow + dictationMinHold {
                dictation = .locked
                lastOptionTapAt = 0
                Log.write("dictation: locked")
                onDictationLock?()
            } else {
                dictation = .idle
                lastOptionTapAt = now
                onDictationCancel?()
            }
        case .spent:
            dictation = .idle
        case .idle, .locked:
            break
        }
    }

    /// Another key or click arrived while the dictation key was held: it is a shortcut, not a dictation.
    private func interruptDictationHold() {
        guard dictation == .holding else { return }
        dictation = .spent
        onDictationCancel?()
    }
}

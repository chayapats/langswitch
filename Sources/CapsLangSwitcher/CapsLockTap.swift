import Cocoa
import Carbon
import CoreGraphics
import LangSwitchCore

enum CapsLockTapError: LocalizedError {
    case eventTapUnavailable
    case eventTapStopped

    var errorDescription: String? {
        switch self {
        case .eventTapUnavailable:
            return "macOS refused to create the keyboard event tap. Confirm Accessibility access and relaunch LangSwitch."
        case .eventTapStopped:
            return "The keyboard event tap became unavailable. LangSwitch restored the previous Caps Lock mapping."
        }
    }
}

/// Captures only key-down/key-up events, forwards every key except F18 unchanged,
/// and delegates reversible Caps Lock remapping to HIDMappingManager.
final class CapsLockTap {
    private static let hotKeyID = EventHotKeyID(signature: 0x4C6E5377, id: 1) // LnSw
    private let mappingManager = HIDMappingManager()

    private var eventTap: CFMachPort?
    private var hotKey: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?
    private var runLoopSource: CFRunLoopSource?
    private var healthTimer: Timer?
    private var wakeObserver: NSObjectProtocol?

    var onTap: (() -> Void)?
    var onFailure: ((Error) -> Void)?
    var isRunning: Bool { eventTap != nil }
    var hasHotKeyFallback: Bool { hotKey != nil }

    func start() throws {
        guard eventTap == nil else { return }

        let mask = CGEventMask(
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue)
        )
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let tapSelf = Unmanaged<CapsLockTap>.fromOpaque(refcon).takeUnretainedValue()
                return tapSelf.handle(type: type, event: event)
            },
            userInfo: refcon
        ) else {
            throw CapsLockTapError.eventTapUnavailable
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)

        do {
            // Create the event tap first. The global remap is applied only after we know
            // that macOS granted the ability to receive the remapped F18 events.
            try mappingManager.activate()
            CGEvent.tapEnable(tap: tap, enable: true)
            installHotKeyFallback()
            startWakeObserver()
            healthTimer = Timer.scheduledTimer(
                withTimeInterval: 2,
                repeats: true
            ) { [weak self] _ in
                guard let self else { return }
                self.verifyEventTap()
                if self.isRunning {
                    self.mappingManager.reapplyActiveIfNeeded()
                }
            }
        } catch {
            removeEventTap()
            throw error
        }
    }

    func stop() {
        removeEventTap()
        mappingManager.restoreOriginal()
    }

    private func removeEventTap() {
        removeHotKeyFallback()
        stopWakeObserver()
        healthTimer?.invalidate()
        healthTimer = nil
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
    }

    /// The HID tap normally consumes F18 before macOS dispatches hot keys.
    /// During Secure Input the tap sees nothing, but macOS can still deliver
    /// the registered F18 shortcut. Keep it registered across both states so
    /// the first press works without polling or racing a change of focus.
    private func installHotKeyFallback() {
        let target = GetApplicationEventTarget()
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let status = InstallEventHandler(target, { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &id
            ) == noErr, id.signature == CapsLockTap.hotKeyID.signature, id.id == CapsLockTap.hotKeyID.id
            else { return OSStatus(eventNotHandledErr) }

            let owner = Unmanaged<CapsLockTap>.fromOpaque(context).takeUnretainedValue()
            owner.onTap?()
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandler)
        guard status == noErr else { return }

        // A conflicting shortcut must not disable the existing event tap.
        if RegisterEventHotKey(
            UInt32(kVK_F18), 0, Self.hotKeyID, target, UInt32(kEventHotKeyExclusive), &hotKey
        ) != noErr {
            removeHotKeyFallback()
        }
    }

    private func removeHotKeyFallback() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let hotKeyHandler { RemoveEventHandler(hotKeyHandler) }
        hotKey = nil
        hotKeyHandler = nil
    }

    private func startWakeObserver() {
        stopWakeObserver()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let self, self.isRunning else { return }
                self.mappingManager.reapplyActive()
            }
        }
    }

    private func stopWakeObserver() {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    private func verifyEventTap() {
        guard let tap = eventTap else { return }

        if CFMachPortIsValid(tap), !CGEvent.tapIsEnabled(tap: tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
        }

        guard CFMachPortIsValid(tap), CGEvent.tapIsEnabled(tap: tap) else {
            stop()
            onFailure?(CapsLockTapError.eventTapStopped)
            return
        }
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_F18) else {
            return Unmanaged.passUnretained(event)
        }

        if type == .keyDown,
           event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            // Called directly (not dispatched) — the tap already runs on the main
            // run loop, so this is the fastest path from key press to switch.
            onTap?()
        }

        // Swallow only F18. Every other key is returned unchanged above.
        return nil
    }
}

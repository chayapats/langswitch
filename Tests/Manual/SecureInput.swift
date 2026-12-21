// Run manually with LangSwitch running, two keyboard layouts and a normal
// text field focused. Posts only F18. Never run as part of "swift test".
import AppKit
import Carbon

func currentSource() -> TISInputSource {
    TISCopyCurrentKeyboardInputSource().takeRetainedValue()
}

func identifier(_ source: TISInputSource) -> String {
    let value = TISGetInputSourceProperty(source, kTISPropertyInputSourceID)!
    return Unmanaged<CFString>.fromOpaque(value).takeUnretainedValue() as String
}

func pressF18(repeatKey: Bool) {
    let source = CGEventSource(stateID: .privateState)
    func post(down: Bool, repeating: Bool = false) {
        let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_F18), keyDown: down)!
        if repeating { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        event.post(tap: .cghidEventTap)
        usleep(20_000)
    }
    post(down: true)
    if repeatKey {
        for _ in 0..<3 { post(down: true, repeating: true) }
    }
    post(down: false)
    RunLoop.main.run(until: Date().addingTimeInterval(0.18))
}

func check(_ stage: String, secure: Bool) -> Bool {
    guard !IsSecureEventInputEnabled() else { return false }
    if secure && EnableSecureEventInput() != noErr { return false }
    defer {
        if secure {
            let status = DisableSecureEventInput()
            precondition(status == noErr, "Could not end the test session")
        }
    }
    guard IsSecureEventInputEnabled() == secure else { return false }
    let initial = identifier(currentSource())
    pressF18(repeatKey: false)
    let next = identifier(currentSource())
    pressF18(repeatKey: true)
    let final = identifier(currentSource())
    let ok = next != initial && final == initial && IsSecureEventInputEnabled() == secure
    print(stage, ok ? "PASS" : "FAIL", initial, "→", next, "→", final)
    return ok
}

// A stuck status tooltip is an AXHelpTag, separate from the brief language HUD.
// Check its source as well, so this catches the regression even on a fresh launch.
func checkStatusButton(_ app: NSRunningApplication) -> Bool {
    guard AXIsProcessTrusted() else {
        print("SKIP menu bar check (Accessibility unavailable)")
        return true
    }
    func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, key as CFString, &value)
        return value
    }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    guard let menuBar = attribute(root, kAXExtrasMenuBarAttribute),
          let items = attribute(menuBar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement],
          let button = items.first,
          let windows = attribute(root, kAXWindowsAttribute) as? [AXUIElement] else {
        print("FAIL could not inspect LangSwitch menu bar button")
        return false
    }
    let help = attribute(button, kAXHelpAttribute) as? String ?? ""
    let hasTooltip = windows.contains { attribute($0, kAXRoleAttribute) as? String == "AXHelpTag" }
    let ok = help.isEmpty && !hasTooltip
    print("Status tooltip", ok ? "PASS" : "FAIL", "AXHelpTag:", hasTooltip, help)
    return ok
}

func run() -> Bool {
    guard !IsSecureEventInputEnabled(), CGPreflightPostEventAccess(),
          let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.chayapats.langswitch").first
    else {
        print("Requires a running LangSwitch, permission to post events and Secure Input initially off.")
        return false
    }
    let original = currentSource()
    defer {
        if identifier(currentSource()) != identifier(original) { TISSelectInputSource(original) }
    }
    let before = check("Before", secure: false)
    let during = check("Secure Input", secure: true)
    let after = check("After", secure: false)
    RunLoop.main.run(until: Date().addingTimeInterval(1.5))
    let noTooltip = checkStatusButton(app)
    return before && during && after && noTooltip
}

exit(run() ? 0 : 1)

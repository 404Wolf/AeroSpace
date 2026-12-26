import AppKit
@preconcurrency @unsafe import CoreGraphics
import ApplicationServices

// Left Option + left mouse drag uses Accessibility to move the window beneath
// the pointer. Right Option stays available to other apps. AeroSpace sees the actual
// mouse button and AX move notifications, allowing its normal tiling drag logic.
@MainActor
final class AltDrag {
    static let shared = AltDrag()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var dragged: AXUIElement?
    private var startMouse = CGPoint.zero
    private var startWindow = CGPoint.zero

    func startIfTrusted() {
        guard tap == nil, AXIsProcessTrusted() else { return }
        let kinds: [CGEventType] = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        let mask = kinds.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        tap = unsafe CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                       eventsOfInterest: mask, callback: { _, type, event, ref in
                                           guard let ref = unsafe ref else { return unsafe Unmanaged.passUnretained(event) }
                                           return unsafe MainActor.assumeIsolated {
                                               unsafe Unmanaged<AltDrag>.fromOpaque(ref).takeUnretainedValue().handle(type, event)
                                           }
                                       }, userInfo: unsafe Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { return }
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func window(at point: CGPoint) -> AXUIElement? {
        var element: AXUIElement?
        guard unsafe AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element) == .success else { return nil }
        for _ in 0 ..< 30 {
            guard let current = element else { return nil }
            var role: CFTypeRef?
            unsafe AXUIElementCopyAttributeValue(current, kAXRoleAttribute as CFString, &role)
            if (role as? String) == kAXWindowRole as String { return current }
            var parent: CFTypeRef?
            guard unsafe AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            element = (parent as! AXUIElement)
        }
        return nil
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            dragged = nil
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return unsafe Unmanaged.passUnretained(event)
        }
        switch type {
            case .leftMouseDown:
                let modifiers = event.flags.intersection([.maskAlternate, .maskCommand, .maskControl, .maskShift])
                guard modifiers == .maskAlternate,
                      CGEventSource.keyState(.combinedSessionState, key: 58),
                      let window = window(at: event.location) else { break }
                var pid: pid_t = 0
                unsafe AXUIElementGetPid(window, &pid)
                guard pid != ProcessInfo.processInfo.processIdentifier else { break }
                var position: CFTypeRef?
                var movable: DarwinBoolean = false
                guard unsafe AXUIElementIsAttributeSettable(window, kAXPositionAttribute as CFString, &movable) == .success,
                      movable.boolValue,
                      unsafe AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &position) == .success,
                      let position, CFGetTypeID(position) == AXValueGetTypeID(),
                      unsafe AXValueGetValue(position as! AXValue, .cgPoint, &startWindow) else { break }
                startMouse = event.location
                dragged = window
                NSRunningApplication(processIdentifier: pid)?.activate(options: [])
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                return nil
            case .leftMouseDragged:
                if let dragged {
                    var position = CGPoint(x: startWindow.x + event.location.x - startMouse.x,
                                           y: startWindow.y + event.location.y - startMouse.y)
                    if let value = unsafe AXValueCreate(.cgPoint, &position) {
                        AXUIElementSetAttributeValue(dragged, kAXPositionAttribute as CFString, value)
                    }
                    return nil
                }
            case .leftMouseUp:
                dragged = nil
            default: break
        }
        return unsafe Unmanaged.passUnretained(event)
    }
}

import AppKit

struct CelebrationDisplay: Identifiable {
    let id: String
    let name: String
    let frame: NSRect
    let visibleFrame: NSRect

    @MainActor
    static var connected: [Self] {
        NSScreen.screens.compactMap { screen in
            guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let displayNumber = displayID.uint32Value
            let id = CGDisplayCreateUUIDFromDisplayID(displayNumber).flatMap {
                CFUUIDCreateString(nil, $0.takeRetainedValue()) as String?
            } ?? "display-\(displayNumber)"
            return Self(id: id, name: screen.localizedName, frame: screen.frame, visibleFrame: screen.visibleFrame)
        }
    }

    static func target(in displays: [Self], selectedID: String, widgetFrame: NSRect) -> Self? {
        if !selectedID.isEmpty { return displays.first { $0.id == selectedID } }
        return display(containingMostOf: widgetFrame, in: displays) ?? displays.first
    }

    static func display(containingMostOf frame: NSRect, in displays: [Self]) -> Self? {
        var largestArea: CGFloat = 0
        var match: Self?
        for display in displays {
            let overlap = frame.intersection(display.frame)
            let area = overlap.width * overlap.height
            if area > largestArea {
                largestArea = area
                match = display
            }
        }
        return match
    }

    func widgetPosition(for size: NSSize) -> NSRect {
        NSRect(x: max(visibleFrame.minX, visibleFrame.maxX - size.width - 22),
               y: max(visibleFrame.minY, visibleFrame.maxY - size.height - 18),
               width: size.width, height: size.height)
    }
}

import Cocoa
import CoreGraphics
import QuartzCore

struct ActiveWindowInfo: Equatable {
    var id: UInt32
    var frame: CGRect
}

class WindowInfo {
    static let shared = WindowInfo()
    private let launchpadLayer = 27
    private var lastCheckTime: CFTimeInterval = -.infinity
    private var cachedWindow: ActiveWindowInfo?

    func getActiveWindow() -> ActiveWindowInfo? {
        let now = CACurrentMediaTime()
        if now - lastCheckTime < 0.5 { return cachedWindow }
        lastCheckTime = now
        cachedWindow = queryActiveWindow()
        return cachedWindow
    }

    func getActiveWindowRect() -> CGRect? {
        getActiveWindow()?.frame
    }

    private func queryActiveWindow() -> ActiveWindowInfo? {
        guard let activePID = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]],
              !isLaunchpadVisible(in: windowList)
        else { return nil }

        for window in windowList {
            guard
                let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                pid == activePID,
                let layer = window[kCGWindowLayer as String] as? Int,
                layer == 0,
                let bounds = window[kCGWindowBounds as String] as? [String: Any],
                let x = bounds["X"] as? CGFloat,
                let y = bounds["Y"] as? CGFloat,
                let width = bounds["Width"] as? CGFloat,
                let height = bounds["Height"] as? CGFloat
            else { continue }

            guard width > 150, height > 150 else { continue }
            let alpha = window[kCGWindowAlpha as String] as? CGFloat ?? 1
            guard alpha > 0.9 else { continue }
            guard window[kCGWindowIsOnscreen as String] as? Bool == true else { continue }
            guard let number = window[kCGWindowNumber as String] as? NSNumber else { continue }

            return ActiveWindowInfo(id: number.uint32Value,
                                    frame: CGRect(x: x, y: y, width: width, height: height))
        }
        return nil
    }

    private func isLaunchpadVisible(in windowList: [[String: Any]]) -> Bool {
        for window in windowList {
            if let ownerName = window[kCGWindowOwnerName as String] as? String, ownerName == "Dock",
               let layer = window[kCGWindowLayer as String] as? Int,
               layer == launchpadLayer {
                return true
            }
        }
        return false
    }

    func cast(from global: CGRect, to local: CGRect, point: CGPoint) -> CGPoint {
        let x = point.x - local.origin.x
        let y = point.y - (global.height - (local.origin.y + local.height))
        return CGPoint(x: x, y: y)
    }
}

import Cocoa
import CoreGraphics
import QuartzCore

struct ActiveWindowInfo: Equatable {
    var id: UInt32
    var frame: CGRect
    /// When `frame` was queried from the window server.
    var sampleTime: CFTimeInterval
}

/// Tracks the focused window. Which window is active is resolved with a full window-list
/// scan every 0.5 s or right after another app activates. The position of that window comes
/// from a single-window query (~0.5 ms of WindowServer IPC): every frame while it may be
/// moving (mouse button held, or it moved within the last 0.5 s), 10 times a second otherwise.
/// Results are shared by the renderers of all displays. Main thread only.
final class WindowInfo {
    static let shared = WindowInfo()
    private let launchpadLayer = 27
    private let scanInterval: CFTimeInterval = 0.5
    /// Displays render in the same run-loop pass; one query per pass is enough.
    private let movingRefreshInterval: CFTimeInterval = 1.0 / 240
    private let idleRefreshInterval: CFTimeInterval = 0.1
    private let movingHoldTime: CFTimeInterval = 0.5
    private var lastScanTime: CFTimeInterval = -.infinity
    private var lastFrameRefreshTime: CFTimeInterval = -.infinity
    private var lastMoveTime: CFTimeInterval = -.infinity
    private var cachedWindow: ActiveWindowInfo?
    private var activationObserver: NSObjectProtocol?

    private init() {
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.lastScanTime = -.infinity
        }
    }

    func getActiveWindow() -> ActiveWindowInfo? {
        let now = CACurrentMediaTime()
        let previous = cachedWindow
        if now - lastScanTime >= scanInterval {
            scan(at: now)
        } else if let window = cachedWindow, now - lastFrameRefreshTime >= refreshInterval(at: now) {
            lastFrameRefreshTime = now
            if let frame = queryFrame(of: window.id) {
                cachedWindow?.frame = frame
                cachedWindow?.sampleTime = now
            } else {
                // Closed, minimized or moved off-screen: find the new active window right away.
                scan(at: now)
            }
        }
        if let previous, let current = cachedWindow, previous.id == current.id, previous.frame != current.frame {
            lastMoveTime = now
        }
        return cachedWindow
    }

    private func refreshInterval(at time: CFTimeInterval) -> CFTimeInterval {
        let mayBeMoving = NSEvent.pressedMouseButtons & 1 != 0 || time - lastMoveTime < movingHoldTime
        return mayBeMoving ? movingRefreshInterval : idleRefreshInterval
    }

    private func scan(at time: CFTimeInterval) {
        lastScanTime = time
        lastFrameRefreshTime = time
        cachedWindow = queryActiveWindow()
    }

    private func queryFrame(of windowID: UInt32) -> CGRect? {
        // The API expects raw CGWindowID values in the array, not CFNumbers:
        // an array of NSNumber silently returns no windows.
        var value = UnsafeRawPointer(bitPattern: UInt(windowID))
        guard let ids = CFArrayCreate(nil, &value, 1, nil),
              let info = (CGWindowListCreateDescriptionFromArray(ids) as? [[String: Any]])?.first,
              info[kCGWindowIsOnscreen as String] as? Bool == true,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds)
        else { return nil }
        return frame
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
                                    frame: CGRect(x: x, y: y, width: width, height: height),
                                    sampleTime: CACurrentMediaTime())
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

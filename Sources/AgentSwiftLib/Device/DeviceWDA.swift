import Foundation

public enum WDAError: Error, CustomStringConvertible {
    case notRunning
    case requestFailed(String)
    case noAlert
    case commandFailed(String)

    public var code: String {
        switch self {
        case .notRunning: return "WDA_NOT_RUNNING"
        case .requestFailed: return "WDA_REQUEST_FAILED"
        case .noAlert: return "WDA_NO_ALERT"
        case .commandFailed: return "WDA_COMMAND_FAILED"
        }
    }

    public var hint: String? {
        switch self {
        case .notRunning:
            return "Start WDA: pymobiledevice3 developer wda start --udid <UDID>"
        case .requestFailed:
            return "Check WDA is running and accessible"
        case .noAlert:
            return nil
        case .commandFailed(let msg):
            return msg
        }
    }

    public var description: String {
        switch self {
        case .notRunning: return "WebDriverAgent is not running"
        case .requestFailed(let msg): return "WDA request failed: \(msg)"
        case .noAlert: return "No alert present"
        case .commandFailed(let msg): return "WDA command failed: \(msg)"
        }
    }
}

public struct DeviceWDA {
    public let udid: String

    public init(udid: String) {
        self.udid = udid
    }

    // MARK: - Tap

    public func tap(x: Double, y: Double) throws {
        let (output, exitCode) = DeviceBridge.runPymobiledevice3([
            "developer", "wda", "tap", String(x), String(y),
            "--udid", udid
        ], timeout: 15)
        guard exitCode == 0 else {
            throw WDAError.commandFailed("tap(\(x),\(y)) failed: \(output)")
        }
    }

    // MARK: - Type Text

    public func typeText(_ text: String) throws {
        let (output, exitCode) = DeviceBridge.runPymobiledevice3([
            "developer", "wda", "type", text,
            "--udid", udid
        ], timeout: 15)
        guard exitCode == 0 else {
            throw WDAError.commandFailed("type failed: \(output)")
        }
    }

    // MARK: - Swipe

    public func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double = 0.5) throws {
        let (output, exitCode) = DeviceBridge.runPymobiledevice3([
            "developer", "wda", "swipe",
            String(fromX), String(fromY), String(toX), String(toY),
            "--udid", udid
        ], timeout: 15)
        guard exitCode == 0 else {
            throw WDAError.commandFailed("swipe failed: \(output)")
        }
    }

    public func swipeDirection(_ direction: String, screenWidth: Double = 390, screenHeight: Double = 844) throws {
        let cx = screenWidth / 2
        let cy = screenHeight / 2
        let dist = screenHeight * 0.3
        switch direction.lowercased() {
        case "up":
            try swipe(fromX: cx, fromY: cy + dist / 2, toX: cx, toY: cy - dist / 2)
        case "down":
            try swipe(fromX: cx, fromY: cy - dist / 2, toX: cx, toY: cy + dist / 2)
        case "left":
            try swipe(fromX: cx + dist / 2, fromY: cy, toX: cx - dist / 2, toY: cy)
        case "right":
            try swipe(fromX: cx - dist / 2, fromY: cy, toX: cx + dist / 2, toY: cy)
        default:
            throw WDAError.commandFailed("Unknown swipe direction: \(direction)")
        }
    }

    // MARK: - Screenshot

    public func screenshot(path: String) throws {
        let (output, exitCode) = DeviceBridge.runPymobiledevice3([
            "developer", "wda", "screenshot", path,
            "--udid", udid
        ], timeout: 15)
        guard exitCode == 0 else {
            throw WDAError.commandFailed("screenshot failed: \(output)")
        }
    }

    // MARK: - Alert Handling

    public func acceptAlert() throws {
        let (output, exitCode) = DeviceBridge.runPymobiledevice3([
            "developer", "wda", "alert-accept",
            "--udid", udid
        ], timeout: 10)
        guard exitCode == 0 else {
            if output.lowercased().contains("no alert") {
                throw WDAError.noAlert
            }
            throw WDAError.commandFailed("accept alert failed: \(output)")
        }
    }

    public func dismissAlert() throws {
        let (output, exitCode) = DeviceBridge.runPymobiledevice3([
            "developer", "wda", "alert-dismiss",
            "--udid", udid
        ], timeout: 10)
        guard exitCode == 0 else {
            if output.lowercased().contains("no alert") {
                throw WDAError.noAlert
            }
            throw WDAError.commandFailed("dismiss alert failed: \(output)")
        }
    }

    public func isAlertPresent() -> Bool {
        let (output, exitCode) = DeviceBridge.runPymobiledevice3([
            "developer", "wda", "alert-text",
            "--udid", udid
        ], timeout: 10)
        return exitCode == 0 && !output.lowercased().contains("no alert")
    }

    // MARK: - Element Listing (WDA)

    public func listElements() throws -> [DeviceElement] {
        let (output, exitCode) = DeviceBridge.runPymobiledevice3([
            "developer", "wda", "list-items",
            "--udid", udid
        ], timeout: 30)
        guard exitCode == 0 else {
            throw WDAError.commandFailed("list-items failed: \(output)")
        }
        guard let data = output.data(using: .utf8) else {
            return []
        }
        return DeviceBridge.parseElementList(data)
    }

    // MARK: - Window Size

    public func windowSize() throws -> (width: Double, height: Double) {
        let (output, exitCode) = DeviceBridge.runPymobiledevice3([
            "developer", "wda", "window-size",
            "--udid", udid
        ], timeout: 10)
        guard exitCode == 0, let data = output.data(using: .utf8) else {
            throw WDAError.commandFailed("window-size failed: \(output)")
        }
        if let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let w = (dict["width"] as? NSNumber)?.doubleValue,
           let h = (dict["height"] as? NSNumber)?.doubleValue {
            return (w, h)
        }
        return (390, 844)
    }

    // MARK: - Status

    public func status() -> Bool {
        let (_, exitCode) = DeviceBridge.runPymobiledevice3([
            "developer", "wda", "status",
            "--udid", udid
        ], timeout: 10)
        return exitCode == 0
    }
}

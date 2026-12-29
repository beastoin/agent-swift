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

    // MARK: - Alert Handling (via DTX accessibility: list-items + press)

    private static let acceptLabels = ["Allow", "OK", "Accept", "Continue", "Open", "Yes",
                                        "Allow While Using App", "Allow Full Access"]
    private static let dismissLabels = ["Don\u{2019}t Allow", "Don't Allow", "Cancel", "Deny",
                                         "Not Now", "No", "Dismiss", "Block"]

    private func dtxElements() throws -> [DeviceElement] {
        let bridge = DeviceBridge(udid: udid)
        return try bridge.listElements()
    }

    private func findAlertButton(labels: [String]) throws -> DeviceElement? {
        let elements = try dtxElements()
        return elements.first { el in
            guard let elLabel = el.label else { return false }
            return labels.contains(where: { elLabel == $0 })
        }
    }

    public func acceptAlert() throws {
        if let label = try wdaTapFirstMatch(Self.acceptLabels) {
            _ = label
            return
        }
        let bridge = DeviceBridge(udid: udid)
        guard let _ = try bridge.pressFirstMatchingLabel(Self.acceptLabels) else {
            throw WDAError.noAlert
        }
    }

    public func dismissAlert() throws {
        if let label = try wdaTapFirstMatch(Self.dismissLabels) {
            _ = label
            return
        }
        let bridge = DeviceBridge(udid: udid)
        guard let _ = try bridge.pressFirstMatchingLabel(Self.dismissLabels) else {
            throw WDAError.noAlert
        }
    }

    private func wdaTapFirstMatch(_ labels: [String]) throws -> String? {
        for label in labels {
            let (output, exitCode) = DeviceBridge.runPymobiledevice3([
                "developer", "wda", "tap",
                "--xctrunner", "com.facebook.WebDriverAgentRunner.xctrunner",
                "--using", "label",
                "--udid", udid,
                label
            ], timeout: 90)
            if exitCode == 0 { return label }
            if output.contains("No element found") { continue }
            if output.contains("not installed") || output.contains("xctrunner") {
                return nil
            }
        }
        return nil
    }

    public func isAlertPresent() -> Bool {
        let allLabels = Self.acceptLabels + Self.dismissLabels
        guard let elements = try? dtxElements() else { return false }
        return elements.contains { el in
            guard let elLabel = el.label else { return false }
            return allLabels.contains(where: { elLabel == $0 })
        }
    }

    public func getAlertText() throws -> String {
        let elements = try dtxElements()
        let allLabels = Self.acceptLabels + Self.dismissLabels
        let hasAlertButton = elements.contains { el in
            guard let elLabel = el.label else { return false }
            return allLabels.contains(where: { elLabel == $0 })
        }
        guard hasAlertButton else { throw WDAError.noAlert }
        let textLabels = elements.compactMap { $0.label }
            .filter { label in !allLabels.contains(where: { label == $0 }) }
        return textLabels.joined(separator: "\n")
    }

    public func getAlertButtons() throws -> [String] {
        let elements = try dtxElements()
        return elements.compactMap { $0.label }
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

import Foundation

public enum DeviceError: Error, CustomStringConvertible {
    case pymobiledevice3NotFound
    case noDeviceConnected
    case deviceNotFound(String)
    case commandFailed(String)
    case invalidResponse(String)
    case accessibilityUnavailable(String)

    public var code: String {
        switch self {
        case .pymobiledevice3NotFound: return "PYMD3_NOT_FOUND"
        case .noDeviceConnected: return "NO_DEVICE_CONNECTED"
        case .deviceNotFound: return "DEVICE_NOT_FOUND"
        case .commandFailed: return "DEVICE_COMMAND_FAILED"
        case .invalidResponse: return "DEVICE_INVALID_RESPONSE"
        case .accessibilityUnavailable: return "DEVICE_AX_UNAVAILABLE"
        }
    }

    public var hint: String? {
        switch self {
        case .pymobiledevice3NotFound:
            return "Install: pip3 install pymobiledevice3 (requires v11.0+)"
        case .noDeviceConnected:
            return "Connect an iOS device via USB and unlock it"
        case .deviceNotFound(let udid):
            return "Device \(udid) not found. Run: pymobiledevice3 usbmux list"
        case .commandFailed(let msg):
            return msg
        case .invalidResponse:
            return nil
        case .accessibilityUnavailable:
            return "Ensure Developer Mode is enabled on the device"
        }
    }

    public var description: String {
        switch self {
        case .pymobiledevice3NotFound: return "pymobiledevice3 not found in PATH"
        case .noDeviceConnected: return "No USB iOS device connected"
        case .deviceNotFound(let udid): return "Device not found: \(udid)"
        case .commandFailed(let msg): return "Device command failed: \(msg)"
        case .invalidResponse(let msg): return "Invalid device response: \(msg)"
        case .accessibilityUnavailable(let msg): return "Accessibility unavailable: \(msg)"
        }
    }
}

public struct DeviceInfo: Codable {
    public let udid: String
    public let name: String
    public let productType: String
    public let osVersion: String

    public init(udid: String, name: String, productType: String, osVersion: String) {
        self.udid = udid; self.name = name
        self.productType = productType; self.osVersion = osVersion
    }
}

public struct DeviceElement: Codable {
    public let identifier: String?
    public let label: String?
    public let role: String?
    public let value: String?
    public let enabled: Bool
    public let frame: ElementFrame?

    public struct ElementFrame: Codable {
        public let x: Double
        public let y: Double
        public let width: Double
        public let height: Double
    }
}

public struct DeviceBridge {
    public let udid: String

    public init(udid: String) {
        self.udid = udid
    }

    // MARK: - Device Discovery

    public static func listDevices() throws -> [DeviceInfo] {
        let (output, exitCode) = runPymobiledevice3(["usbmux", "list"])
        guard exitCode == 0 else {
            if output.contains("command not found") || output.contains("No such file") {
                throw DeviceError.pymobiledevice3NotFound
            }
            throw DeviceError.commandFailed(output)
        }

        guard let data = output.data(using: .utf8) else {
            return []
        }

        return parseDeviceList(data)
    }

    public static func autoDetect() throws -> DeviceBridge {
        let devices = try listDevices()
        guard let first = devices.first else {
            throw DeviceError.noDeviceConnected
        }
        return DeviceBridge(udid: first.udid)
    }

    public static func connect(udid: String) throws -> DeviceBridge {
        let devices = try listDevices()
        guard devices.contains(where: { $0.udid == udid }) else {
            throw DeviceError.deviceNotFound(udid)
        }
        return DeviceBridge(udid: udid)
    }

    // MARK: - Accessibility Tree (DTX)

    public func listElements() throws -> [DeviceElement] {
        let (output, exitCode) = Self.runPymobiledevice3([
            "developer", "accessibility", "list-items",
            "--udid", udid
        ], timeout: 30)
        guard exitCode == 0 else {
            throw DeviceError.accessibilityUnavailable(output)
        }
        guard let data = output.data(using: .utf8) else {
            return []
        }
        return Self.parseElementList(data)
    }

    public func pressElement(identifier: String) throws {
        let result = Self.runPython3(Self.dtxPressScript, args: [udid, identifier], timeout: 20)
        guard result.1 == 0 else {
            throw DeviceError.commandFailed("DTX press failed: \(result.0)")
        }
    }

    public func pressElementByCaption(_ caption: String) throws {
        let result = Self.runPython3(Self.dtxPressScript, args: [udid, "--caption", caption], timeout: 30)
        guard result.1 == 0 else {
            throw DeviceError.commandFailed("DTX press by caption failed: \(result.0)")
        }
    }

    /// Press the first element whose caption contains one of the given labels (single DTX connection).
    public func pressFirstMatchingLabel(_ labels: [String]) throws -> String? {
        let labelsJson = try String(data: JSONSerialization.data(withJSONObject: labels), encoding: .utf8) ?? "[]"
        let result = Self.runPython3(Self.dtxPressByLabelsScript, args: [udid, labelsJson], timeout: 30)
        guard result.1 == 0 else {
            throw DeviceError.commandFailed("DTX press-by-labels failed: \(result.0)")
        }
        if let data = result.0.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let pressed = json["pressed"] as? String {
            return pressed
        }
        return nil
    }

    // MARK: - WDA (WebDriverAgent)

    public func wdaTap(label: String, passcode: String? = nil) throws {
        let result = Self.runPython3(Self.wdaTapScript, args: [udid, label] + (passcode.map { [$0] } ?? []), timeout: 75)
        guard result.1 == 0 else {
            throw DeviceError.commandFailed("WDA tap failed: \(result.0)")
        }
    }

    public func wdaListItems() throws -> [[String: Any]] {
        let (output, exitCode) = Self.runPymobiledevice3([
            "developer", "wda", "list-items",
            "--xctrunner", "com.facebook.WebDriverAgentRunner.xctrunner",
            "--udid", udid
        ], timeout: 30)
        guard exitCode == 0 else {
            throw DeviceError.commandFailed("WDA list-items failed: \(output)")
        }
        guard let data = output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return json
    }

    public func wdaType(text: String) throws {
        let (output, exitCode) = Self.runPymobiledevice3([
            "developer", "wda", "type", text,
            "--xctrunner", "com.facebook.WebDriverAgentRunner.xctrunner",
            "--udid", udid
        ], timeout: 15)
        guard exitCode == 0 else {
            throw DeviceError.commandFailed("WDA type failed: \(output)")
        }
    }

    // MARK: - HID Input

    public func hidTap(x: Double, y: Double) throws {
        let (output, exitCode) = Self.runPymobiledevice3([
            "developer", "core-device", "hid", "tap",
            String(x), String(y),
            "--udid", udid
        ], timeout: 10)
        guard exitCode == 0 else {
            throw DeviceError.commandFailed("HID tap failed: \(output)")
        }
    }

    public func hidKeyPress(usagePage: Int, usageCode: Int) throws {
        let (output, exitCode) = Self.runPymobiledevice3([
            "developer", "core-device", "hid", "raw-button",
            String(format: "0x%02X", usagePage),
            String(format: "0x%02X", usageCode),
            "press",
            "--udid", udid
        ], timeout: 10)
        guard exitCode == 0 else {
            throw DeviceError.commandFailed("HID key press failed: \(output)")
        }
    }

    public func enterPasscode(_ passcode: String) throws {
        let keyMap: [Character: Int] = [
            "0": 0x27, "1": 0x1E, "2": 0x1F, "3": 0x20,
            "4": 0x21, "5": 0x22, "6": 0x23, "7": 0x24,
            "8": 0x25, "9": 0x26
        ]
        for digit in passcode {
            guard let usageCode = keyMap[digit] else {
                throw DeviceError.commandFailed("Invalid passcode digit: \(digit)")
            }
            try hidKeyPress(usagePage: 0x07, usageCode: usageCode)
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    public func hidDrag(fromX: Double, fromY: Double, toX: Double, toY: Double) throws {
        let (output, exitCode) = Self.runPymobiledevice3([
            "developer", "core-device", "hid", "drag",
            String(fromX), String(fromY), String(toX), String(toY),
            "--udid", udid
        ], timeout: 10)
        guard exitCode == 0 else {
            throw DeviceError.commandFailed("HID drag failed: \(output)")
        }
    }

    // MARK: - Screenshot (DVT)

    public func screenshot(path: String) throws {
        let (output, exitCode) = Self.runPymobiledevice3([
            "developer", "dvt", "screenshot", path,
            "--udid", udid
        ], timeout: 15)
        guard exitCode == 0 else {
            throw DeviceError.commandFailed("screenshot failed: \(output)")
        }
    }

    // MARK: - Doctor Checks

    public struct DoctorResult {
        public var pymobiledevice3Installed: Bool = false
        public var pymobiledevice3Version: String?
        public var deviceConnected: Bool = false
        public var deviceCount: Int = 0
        public var devices: [DeviceInfo] = []
        public var dtxAccessible: Bool = false
        public var wdaInstalled: Bool = false
        public var ddiVersion: String?
        public var ddiSufficient: Bool = false
        public var errors: [String] = []
    }

    public static func doctor() -> DoctorResult {
        var result = DoctorResult()

        if findPymobiledevice3() != nil {
            result.pymobiledevice3Installed = true
            let (pipOut, pipCode) = shellCommand("/usr/bin/env", ["pip3", "show", "pymobiledevice3"])
            if pipCode == 0, let vLine = pipOut.components(separatedBy: "\n").first(where: { $0.hasPrefix("Version:") }) {
                result.pymobiledevice3Version = vLine.replacingOccurrences(of: "Version:", with: "").trimmingCharacters(in: .whitespaces)
            }
        } else {
            result.errors.append("pymobiledevice3 not found")
            return result
        }

        if let devices = try? listDevices() {
            result.devices = devices
            result.deviceCount = devices.count
            result.deviceConnected = !devices.isEmpty
        } else {
            result.errors.append("Failed to list devices")
        }

        if let first = result.devices.first {
            let bridge = DeviceBridge(udid: first.udid)
            if let _ = try? bridge.listElements() {
                result.dtxAccessible = true
            } else {
                result.errors.append("DTX accessibility not reachable")
            }

            result.ddiVersion = bridge.getDDIVersion()
            if let ver = result.ddiVersion {
                result.ddiSufficient = Self.isDDISufficient(ver)
            }

            result.wdaInstalled = bridge.isWdaInstalled()
        }

        return result
    }

    public func getDDIVersion() -> String? {
        let (output, exitCode) = Self.runPymobiledevice3([
            "mounter", "list", "--udid", udid
        ], timeout: 15)
        guard exitCode == 0, let data = output.data(using: .utf8) else { return nil }
        guard let jsonArray = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let first = jsonArray.first,
              let versionInfo = first["PersonalizedImageVersionInfo"] as? [String: Any],
              let buildVersion = versionInfo["ProductBuildVersion"] as? String else {
            return nil
        }
        return buildVersion
    }

    static func isDDISufficient(_ buildVersion: String) -> Bool {
        let digits = buildVersion.prefix(while: { $0.isNumber })
        guard let major = Int(digits) else { return false }
        return major >= 27
    }

    public func isWdaInstalled() -> Bool {
        let (output, exitCode) = Self.runPymobiledevice3([
            "developer", "core-device", "list-apps", "--udid", udid
        ], timeout: 30)
        guard exitCode == 0 else { return false }
        return output.contains("com.facebook.WebDriverAgentRunner")
    }

    // MARK: - Python Scripts (embedded)

    static let dtxPressByLabelsScript = """
    import asyncio, json, sys, os
    async def main():
        from pymobiledevice3.remote.userspace_tunnel import establish_userspace_rsd
        from pymobiledevice3.services.accessibilityaudit import AccessibilityAudit
        udid = sys.argv[1]
        labels = json.loads(sys.argv[2])
        labels_lower = [l.lower() for l in labels]
        rsd = await establish_userspace_rsd(serial=udid)
        async with AccessibilityAudit(lockdown=rsd) as audit:
            async for el in audit.iter_elements():
                caption = el.caption or ""
                parts = [p.strip() for p in caption.rsplit(",", 1)]
                el_label = parts[0] if len(parts) >= 2 else caption
                if el_label.lower() in labels_lower:
                    await audit.perform_press(el.element.identifier)
                    print(json.dumps({"success": True, "pressed": el_label}))
                    sys.stdout.flush()
                    os._exit(0)
            print(json.dumps({"error": "no_match"}))
            sys.stdout.flush()
            os._exit(1)
    asyncio.run(main())
    """

    static let dtxPressScript = """
    import asyncio, json, sys, os
    from pymobiledevice3.remote.userspace_tunnel import establish_userspace_rsd
    from pymobiledevice3.services.accessibilityaudit import AccessibilityAudit
    async def main():
        udid, mode = sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else "id"
        target = sys.argv[3] if len(sys.argv) > 3 else sys.argv[2] if mode != "--caption" else sys.argv[3]
        if mode == "--caption":
            target = sys.argv[3]
        else:
            target = sys.argv[2]
            mode = "id"
        rsd = await establish_userspace_rsd(serial=udid)
        async with AccessibilityAudit(lockdown=rsd) as audit:
            async for el in audit.iter_elements():
                caption = el.caption or ""
                uid = el.estimated_uid if hasattr(el, 'estimated_uid') else ""
                if mode == "--caption" and target.lower() in caption.lower():
                    await audit.perform_press(el.element.identifier)
                    print(json.dumps({"success": True, "pressed": caption}))
                    sys.stdout.flush()
                    os._exit(0)
                elif mode == "id" and uid == target:
                    await audit.perform_press(el.element.identifier)
                    print(json.dumps({"success": True, "pressed": caption}))
                    sys.stdout.flush()
                    os._exit(0)
            print(json.dumps({"error": "not_found"}))
            sys.stdout.flush()
            os._exit(1)
    asyncio.run(main())
    """

    static let wdaTapScript = """
    import asyncio, json, sys, os, shutil

    UDID = sys.argv[1]
    TARGET_LABEL = sys.argv[2]
    PASSCODE = sys.argv[3] if len(sys.argv) > 3 else None

    PYMD3 = None
    for p in ["/usr/local/bin/pymobiledevice3", "/opt/homebrew/bin/pymobiledevice3"]:
        if os.path.isfile(p):
            PYMD3 = p
            break
    if PYMD3 is None:
        PYMD3 = shutil.which("pymobiledevice3")

    key_map = {"0":"0x27","1":"0x1E","2":"0x1F","3":"0x20",
               "4":"0x21","5":"0x22","6":"0x23","7":"0x24",
               "8":"0x25","9":"0x26"}

    async def main():
        from pymobiledevice3.remote.userspace_tunnel import establish_userspace_rsd
        from pymobiledevice3.services.wda import WdaServiceClient, DEFAULT_WDA_PORT
        from pymobiledevice3.services.dvt.testmanaged.xcuitest import TestConfig, XCUITestService
        from pymobiledevice3 import usbmux
        from pymobiledevice3.exceptions import ConnectionFailedError
        from contextlib import suppress

        rsd = await establish_userspace_rsd(serial=UDID)
        cfg = await TestConfig.create_for(rsd, runner_bundle_id="com.facebook.WebDriverAgentRunner.xctrunner")
        ts = XCUITestService(rsd)
        xctrunner_task = asyncio.create_task(ts.run(cfg))

        if PASSCODE:
            await asyncio.sleep(2)
            for d in PASSCODE:
                code = key_map.get(d)
                if code:
                    proc = await asyncio.create_subprocess_exec(
                        PYMD3, "developer", "core-device", "hid",
                        "raw-button", "0x07", code, "press", "--udid", UDID,
                        stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL)
                    await proc.wait()
                    await asyncio.sleep(0.3)

        deadline = asyncio.get_running_loop().time() + 30.0
        while True:
            if xctrunner_task.done():
                xctrunner_task.result()
                raise RuntimeError("XCTest runner exited")
            if asyncio.get_running_loop().time() >= deadline:
                raise TimeoutError("WDA did not start within 30s")
            dev = await usbmux.select_device(UDID)
            try:
                probe = await dev.connect(DEFAULT_WDA_PORT)
                probe.close()
                break
            except (ConnectionFailedError, ConnectionRefusedError, OSError):
                await asyncio.sleep(0.5)

        await asyncio.sleep(3)
        client = WdaServiceClient(service_provider=rsd, port=DEFAULT_WDA_PORT, timeout=15.0)
        sid = await client.start_session()

        for strategy in ["accessibility id", "name"]:
            try:
                eid = await asyncio.wait_for(
                    client.find_element(using=strategy, value=TARGET_LABEL, session_id=sid), timeout=10)
                await asyncio.wait_for(
                    client.click(element_id=eid, session_id=sid), timeout=10)
                print(json.dumps({"success": True, "tapped": TARGET_LABEL, "strategy": strategy}))
                xctrunner_task.cancel()
                with suppress(asyncio.CancelledError):
                    await xctrunner_task
                return
            except Exception:
                continue

        xctrunner_task.cancel()
        with suppress(asyncio.CancelledError):
            await xctrunner_task
        print(json.dumps({"success": False, "error": "element not found"}), file=sys.stderr)
        sys.exit(1)

    asyncio.run(main())
    """

    // MARK: - Process Execution

    public static func runPython3(_ script: String, args: [String], timeout: TimeInterval = 30) -> (String, Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-c", script] + args

        let pipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = pipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            return ("Failed to run python3: \(error)", 1)
        }

        let group = DispatchGroup()
        var stdoutData = Data()
        var stderrData = Data()

        group.enter()
        DispatchQueue.global().async {
            stdoutData = pipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            stderrData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        timer.schedule(deadline: .now() + timeout)
        let timedOut = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
        timedOut.initialize(to: false)
        timer.setEventHandler {
            if process.isRunning {
                timedOut.pointee = true
                process.terminate()
            }
        }
        timer.resume()

        process.waitUntilExit()
        timer.cancel()
        group.wait()

        let didTimeout = timedOut.pointee
        timedOut.deallocate()

        if didTimeout {
            return ("python3 command timed out after \(Int(timeout))s", 124)
        }

        let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
        let stderr = String(data: stderrData, encoding: .utf8) ?? ""
        return (stdout.isEmpty ? stderr : stdout, process.terminationStatus)
    }

    public static func runPymobiledevice3(_ args: [String], timeout: TimeInterval = 30) -> (String, Int32) {
        let process = Process()

        let whichResult = findPymobiledevice3()
        guard let execPath = whichResult else {
            return ("pymobiledevice3 not found in PATH", 127)
        }

        process.executableURL = URL(fileURLWithPath: execPath)
        process.arguments = args

        let pipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = pipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            return ("Failed to run pymobiledevice3: \(error)", 1)
        }

        let group = DispatchGroup()
        var stdoutData = Data()
        var stderrData = Data()

        group.enter()
        DispatchQueue.global().async {
            stdoutData = pipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            stderrData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        timer.schedule(deadline: .now() + timeout)
        let timedOut = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
        timedOut.initialize(to: false)
        timer.setEventHandler {
            if process.isRunning {
                timedOut.pointee = true
                process.terminate()
            }
        }
        timer.resume()

        process.waitUntilExit()
        timer.cancel()
        group.wait()

        let didTimeout = timedOut.pointee
        timedOut.deallocate()

        if didTimeout {
            return ("pymobiledevice3 command timed out after \(Int(timeout))s", 124)
        }

        let stdout = Self.stripAnsi(String(data: stdoutData, encoding: .utf8) ?? "")
        let stderr = Self.stripAnsi(String(data: stderrData, encoding: .utf8) ?? "")
        return (stdout.isEmpty ? stderr : stdout, process.terminationStatus)
    }

    public static func findPymobiledevice3() -> String? {
        let candidates = [
            "/usr/local/bin/pymobiledevice3",
            "/opt/homebrew/bin/pymobiledevice3",
        ]
        for path in candidates {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        let (whichOut, whichCode) = shellWhich("pymobiledevice3")
        if whichCode == 0 {
            let path = whichOut.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty { return path }
        }
        return nil
    }

    public static func shellRun(_ executable: String, _ args: [String], timeout: TimeInterval = 30) -> (String, Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        let pipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = pipe
        process.standardError = errPipe
        do {
            try process.run()
        } catch {
            return ("Failed to run \(executable): \(error)", 1)
        }

        let group = DispatchGroup()
        var stdoutData = Data()
        var stderrData = Data()
        group.enter()
        DispatchQueue.global().async { stdoutData = pipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter()
        DispatchQueue.global().async { stderrData = errPipe.fileHandleForReading.readDataToEndOfFile(); group.leave() }

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        timer.schedule(deadline: .now() + timeout)
        let timedOut = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
        timedOut.initialize(to: false)
        timer.setEventHandler { if process.isRunning { timedOut.pointee = true; process.terminate() } }
        timer.resume()
        process.waitUntilExit()
        timer.cancel()
        group.wait()
        let didTimeout = timedOut.pointee
        timedOut.deallocate()
        if didTimeout { return ("command timed out after \(Int(timeout))s", 124) }
        let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
        let stderr = String(data: stderrData, encoding: .utf8) ?? ""
        return (stdout.isEmpty ? stderr : stdout, process.terminationStatus)
    }

    private static func shellCommand(_ executable: String, _ args: [String]) -> (String, Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return (String(data: data, encoding: .utf8) ?? "", process.terminationStatus)
        } catch {
            return ("", 1)
        }
    }

    private static func shellWhich(_ cmd: String) -> (String, Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        process.arguments = [cmd]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return (String(data: data, encoding: .utf8) ?? "", process.terminationStatus)
        } catch {
            return ("", 1)
        }
    }

    static func stripAnsi(_ str: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "\\x1B\\[[0-9;]*[A-Za-z]") else { return str }
        return regex.stringByReplacingMatches(in: str, range: NSRange(str.startIndex..., in: str), withTemplate: "")
    }

    // MARK: - Parsing

    static func parseDeviceList(_ data: Data) -> [DeviceInfo] {
        guard let jsonArray = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            if let jsonObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let udid = jsonObj["UniqueDeviceID"] as? String ?? jsonObj["SerialNumber"] as? String {
                return [DeviceInfo(
                    udid: udid,
                    name: jsonObj["DeviceName"] as? String ?? "Unknown",
                    productType: jsonObj["ProductType"] as? String ?? "Unknown",
                    osVersion: jsonObj["ProductVersion"] as? String ?? "Unknown"
                )]
            }
            return parseDeviceListText(data)
        }

        return jsonArray.compactMap { dict in
            guard let udid = dict["UniqueDeviceID"] as? String ?? dict["Identifier"] as? String ?? dict["SerialNumber"] as? String else {
                return nil
            }
            return DeviceInfo(
                udid: udid,
                name: dict["DeviceName"] as? String ?? dict["ProductName"] as? String ?? "Unknown",
                productType: dict["ProductType"] as? String ?? "Unknown",
                osVersion: dict["ProductVersion"] as? String ?? "Unknown"
            )
        }
    }

    static func parseDeviceListText(_ data: Data) -> [DeviceInfo] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        var devices: [DeviceInfo] = []
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.contains("UniqueDeviceID") || trimmed.count >= 24 {
                let parts = trimmed.components(separatedBy: " ").filter { !$0.isEmpty }
                if let udid = parts.first(where: { $0.count >= 24 && $0.contains("-") }) {
                    devices.append(DeviceInfo(udid: udid, name: "USB Device", productType: "Unknown", osVersion: "Unknown"))
                }
            }
        }
        return devices
    }

    static func parseElementList(_ data: Data) -> [DeviceElement] {
        guard let jsonArray = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return parseElementListNested(data)
        }

        return jsonArray.compactMap { dict in
            parseOneElement(dict)
        }
    }

    private static func parseElementListNested(_ data: Data) -> [DeviceElement] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var elements: [DeviceElement] = []
        flattenElements(root, into: &elements)
        return elements
    }

    private static func flattenElements(_ obj: Any, into elements: inout [DeviceElement]) {
        if let dict = obj as? [String: Any] {
            if dict["AXUniqueId"] != nil || dict["identifier"] != nil || dict["label"] != nil {
                if let el = parseOneElement(dict) {
                    elements.append(el)
                }
            }
            if let children = dict["children"] as? [Any] {
                for child in children { flattenElements(child, into: &elements) }
            }
            for (key, value) in dict where key != "children" {
                if value is [Any] || value is [String: Any] {
                    flattenElements(value, into: &elements)
                }
            }
        } else if let arr = obj as? [Any] {
            for item in arr { flattenElements(item, into: &elements) }
        }
    }

    private static func parseOneElement(_ dict: [String: Any]) -> DeviceElement? {
        var identifier = dict["AXUniqueId"] as? String ?? dict["identifier"] as? String
        var label = dict["AXLabel"] as? String ?? dict["label"] as? String
        var role = dict["AXRole"] as? String ?? dict["role"] as? String ?? dict["type"] as? String
        let value = dict["AXValue"] as? String ?? dict["value"] as? String

        // DTX accessibility list-items uses caption/estimated_uid/platform_identifier
        if identifier == nil {
            identifier = dict["estimated_uid"] as? String ?? dict["platform_identifier"] as? String
        }
        if label == nil || role == nil, let caption = dict["caption"] as? String ?? dict["spoken_description"] as? String {
            let parts = caption.components(separatedBy: ", ")
            if parts.count >= 2 {
                if label == nil { label = parts.dropLast().joined(separator: ", ") }
                if role == nil { role = parts.last }
            } else if label == nil {
                label = caption
            }
        }

        let enabled: Bool
        if let e = dict["AXEnabled"] as? Bool ?? dict["enabled"] as? Bool {
            enabled = e
        } else {
            enabled = true
        }

        var frame: DeviceElement.ElementFrame?
        if let f = dict["AXFrame"] as? [String: Any] ?? dict["frame"] as? [String: Any] ?? dict["rect"] as? [String: Any] {
            let x = (f["x"] as? NSNumber)?.doubleValue ?? (f["X"] as? NSNumber)?.doubleValue ?? 0
            let y = (f["y"] as? NSNumber)?.doubleValue ?? (f["Y"] as? NSNumber)?.doubleValue ?? 0
            let w = (f["width"] as? NSNumber)?.doubleValue ?? (f["Width"] as? NSNumber)?.doubleValue ?? 0
            let h = (f["height"] as? NSNumber)?.doubleValue ?? (f["Height"] as? NSNumber)?.doubleValue ?? 0
            frame = DeviceElement.ElementFrame(x: x, y: y, width: w, height: h)
        }

        if identifier == nil && label == nil && role == nil { return nil }

        return DeviceElement(
            identifier: identifier,
            label: label,
            role: role,
            value: value,
            enabled: enabled,
            frame: frame
        )
    }
}

import ArgumentParser
import ApplicationServices
import Foundation
import AppKit
import Vision
import AgentSwiftLib

struct AgentSwift: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent-swift",
        abstract: "CLI for AI agents to control macOS apps via Accessibility API",
        version: "0.18.0",
        subcommands: [
            DoctorCommand.self,
            ConnectCommand.self,
            DisconnectCommand.self,
            StatusCommand.self,
            SnapshotCommand.self,
            PressCommand.self,
            FillCommand.self,
            GetCommand.self,
            FindCommand.self,
            ScreenshotCommand.self,
            IsCommand.self,
            WaitCommand.self,
            ScrollCommand.self,
            ClickCommand.self,
            TypeCommand.self,
            SwipeCommand.self,
            RecordCommand.self,
            MenuBarCommand.self,
            CollectArtifactsCommand.self,
            DismissCommand.self,
            AlertCommand.self,
            PermissionCommand.self,
            WdaAuthCommand.self,
            SetupWdaCommand.self,
            SchemaCommand.self
        ]
    )

}

// Resolve JSON mode: --json flag > AGENT_SWIFT_JSON env > non-TTY auto-detect
func resolveJsonMode() {
    // If --json is already in args, do nothing
    let args = CommandLine.arguments
    if args.contains("--json") { return }
    // Check env var
    if ProcessInfo.processInfo.environment["AGENT_SWIFT_JSON"] == "1" {
        setenv("AGENT_SWIFT_JSON", "1", 1)
    } else if isatty(STDOUT_FILENO) == 0 {
        // Non-TTY → auto-JSON
        setenv("AGENT_SWIFT_JSON", "1", 1)
    }
}
resolveJsonMode()

do {
    var command = try AgentSwift.parseAsRoot()
    try command.run()
} catch {
    let exitCode = AgentSwift.exitCode(for: error)
    let msg = AgentSwift.fullMessage(for: error)
    if exitCode == .success {
        // --help and --version
        if !msg.isEmpty { print(msg) }
    } else {
        // Errors -> stderr, remap all non-zero to exit 2 (agent contract)
        if !msg.isEmpty {
            FileHandle.standardError.write(Data((msg + "\n").utf8))
        }
    }
    Darwin.exit(exitCode.rawValue == 0 ? 0 : exitCode.rawValue == 1 ? 1 : 2)
}

// MARK: - Global options

struct GlobalOptions: ParsableArguments {
    @Flag(name: .long, help: "Output JSON")
    var json = false

    @Flag(name: .long, help: "Validate without executing (mutating commands only)")
    var dryRun = false

    /// Resolved JSON mode: flag > env var > TTY detection
    var useJson: Bool {
        return json || ProcessInfo.processInfo.environment["AGENT_SWIFT_JSON"] == "1"
    }
}

// MARK: - Doctor

struct DoctorCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "doctor", abstract: "Check prerequisites and diagnose issues")

    @OptionGroup var globals: GlobalOptions

    @Option(name: .long, help: "Diagnose target app TCC/signing (bundle ID or .app path)")
    var targetApp: String?

    @Flag(name: .long, help: "Check physical iOS device prerequisites (pymobiledevice3, USB connection)")
    var device = false

    struct Check: Codable {
        let name: String
        let status: String
        let message: String
        var fix: String?
    }

    struct DoctorResult: Codable {
        let checks: [Check]
        let allPass: Bool
        var target: TargetInfo?
    }

    struct TargetInfo: Codable {
        let bundleId: String?
        let pid: Int?
        let signed: Bool
        let identity: String?
    }

    func run() throws {
        var checks: [Check] = []

        let session = SessionStore().load()

        if session.isVphoneMode {
            let socketPath = session.vphoneSocket ?? VphoneBridge.defaultSocketPath(for: session.vphoneVM ?? "unknown")
            let socketExists = FileManager.default.fileExists(atPath: socketPath)
            checks.append(Check(
                name: "vphone_socket",
                status: socketExists ? "pass" : "fail",
                message: socketExists ? "vphone socket found: \(session.vphoneVM ?? "unknown")" : "vphone socket not found: \(socketPath)",
                fix: socketExists ? nil : "Check VM is running: ls ~/.vphone/VMs/*/vphone.sock"
            ))
        } else if session.isMirrorMode {
            let mirrorRunning = MirrorBridge.isRunning()
            checks.append(Check(
                name: "iphone_mirroring",
                status: mirrorRunning ? "pass" : "fail",
                message: mirrorRunning ? "iPhone Mirroring is running" : "iPhone Mirroring is not running",
                fix: mirrorRunning ? nil : "Open iPhone Mirroring: open -a 'iPhone Mirroring'"
            ))

            let axTrusted = AXClient.isTrusted(prompt: false)
            checks.append(Check(
                name: "accessibility",
                status: axTrusted ? "pass" : "fail",
                message: axTrusted ? "Accessibility access granted" : "Accessibility access NOT granted",
                fix: axTrusted ? nil : "Grant access in System Settings > Privacy & Security > Accessibility"
            ))
        } else if session.isSimulatorMode {
            let idbAvail = IdbBridge.isIdbAvailable()
            checks.append(Check(
                name: "idb",
                status: idbAvail ? "pass" : "fail",
                message: idbAvail ? "idb CLI available" : "idb CLI not found",
                fix: idbAvail ? nil : "Install: brew install facebook/fb/idb-companion facebook/fb/idb-cli"
            ))

            if let udid = session.simulatorUDID {
                let bridge = SimulatorBridge(udid: udid)
                let devices = (try? SimulatorBridge.listDevices()) ?? []
                let booted = devices.first(where: { $0.udid == udid && $0.isBooted })
                checks.append(Check(
                    name: "simulator",
                    status: booted != nil ? "pass" : "fail",
                    message: booted != nil ? "Simulator \(session.simulatorDeviceType ?? udid) is booted" : "Simulator \(udid) is not booted",
                    fix: booted != nil ? nil : "Boot simulator: xcrun simctl boot \(udid)"
                ))

                // Functional probe: check if idb accessibility works
                if idbAvail && booted != nil {
                    let simAX = SimAXBridge(udid: udid)
                    let (idbOk, idbDiag) = simAX.probeIdb()
                    if idbOk {
                        checks.append(Check(
                            name: "idb_accessibility",
                            status: "pass",
                            message: idbDiag
                        ))
                    } else {
                        // idb failed — check AX fallback
                        let (axOk, axDiag) = simAX.probeAXAccess()
                        checks.append(Check(
                            name: "idb_accessibility",
                            status: axOk ? "warn" : "fail",
                            message: "idb: \(idbDiag)" + (axOk ? " (AX fallback available: \(axDiag))" : " (AX fallback: \(axDiag))"),
                            fix: axOk ? nil : "Grant Accessibility access in System Settings > Privacy & Security > Accessibility"
                        ))
                    }
                }
                _ = bridge
            }
        } else {
            let trusted = AXClient.isTrusted(prompt: false)
            checks.append(Check(
                name: "accessibility",
                status: trusted ? "pass" : "fail",
                message: trusted ? "Accessibility access granted" : "Accessibility access NOT granted",
                fix: trusted ? nil : "Grant access in System Settings > Privacy & Security > Accessibility"
            ))

            // SkyLight background input check
            let skylight = SkyLightBridge.shared
            checks.append(Check(
                name: "background_input",
                status: skylight.isAvailable ? "pass" : "warn",
                message: skylight.isAvailable
                    ? "SkyLight background input available (\(skylight.diagnostic))"
                    : "SkyLight not available — background mode disabled (\(skylight.diagnostic))",
                fix: skylight.isAvailable ? nil : "Background mode requires macOS with SkyLight framework. Foreground mode will be used."
            ))

            if session.isConnected, let pid = session.pid {
                let running = AXClient.isProcessRunning(pid: pid)
                checks.append(Check(
                    name: "target_app",
                    status: running ? "pass" : "fail",
                    message: running ? "Target app (PID \(pid)) is running" : "Target app (PID \(pid)) is NOT running",
                    fix: running ? nil : "Reconnect with: agent-swift connect"
                ))

                // WindowID resolution check
                if running {
                    let hasWindow = session.windowID != nil
                    checks.append(Check(
                        name: "window_id",
                        status: hasWindow ? "pass" : "warn",
                        message: hasWindow
                            ? "Window ID resolved: \(session.windowID!)"
                            : "No window ID — background click/scroll unavailable",
                        fix: hasWindow ? nil : "Reconnect: agent-swift connect (ensures window ID is captured)"
                    ))
                }
            }
        }

        // Physical device diagnostics (--device)
        if device || session.isDeviceMode {
            let doctorResult = DeviceBridge.doctor()
            checks.append(Check(
                name: "pymobiledevice3",
                status: doctorResult.pymobiledevice3Installed ? "pass" : "fail",
                message: doctorResult.pymobiledevice3Installed
                    ? "pymobiledevice3 installed (\(doctorResult.pymobiledevice3Version ?? "unknown"))"
                    : "pymobiledevice3 not found",
                fix: doctorResult.pymobiledevice3Installed ? nil : "Install: pip3 install pymobiledevice3"
            ))
            checks.append(Check(
                name: "usb_device",
                status: doctorResult.deviceConnected ? "pass" : "fail",
                message: doctorResult.deviceConnected
                    ? "\(doctorResult.deviceCount) USB device(s) connected"
                    : "No USB iOS device connected",
                fix: doctorResult.deviceConnected ? nil : "Connect an iOS device via USB and unlock it"
            ))
            if doctorResult.deviceConnected {
                checks.append(Check(
                    name: "dtx_accessibility",
                    status: doctorResult.dtxAccessible ? "pass" : "warn",
                    message: doctorResult.dtxAccessible
                        ? "DTX accessibility reachable"
                        : "DTX accessibility not reachable — WDA fallback needed",
                    fix: doctorResult.dtxAccessible ? nil : "Ensure Developer Mode is enabled on the device"
                ))

                if let ddiVer = doctorResult.ddiVersion {
                    checks.append(Check(
                        name: "ddi_version",
                        status: doctorResult.ddiSufficient ? "pass" : "warn",
                        message: doctorResult.ddiSufficient
                            ? "DDI version \(ddiVer) (HID services available)"
                            : "DDI version \(ddiVer) — HID tap/keyboard blocked (needs 27B52+)",
                        fix: doctorResult.ddiSufficient ? nil : "Update DDI while device is unlocked: pymobiledevice3 mounter auto-mount --replace --udid <UDID>"
                    ))
                }

                checks.append(Check(
                    name: "wda_installed",
                    status: doctorResult.wdaInstalled ? "pass" : "warn",
                    message: doctorResult.wdaInstalled
                        ? "WebDriverAgent installed on device"
                        : "WebDriverAgent not installed — alert accept/dismiss requires WDA for permission dialogs",
                    fix: doctorResult.wdaInstalled ? nil : "Install WDA: agent-swift setup-wda --udid <UDID>"
                ))
            }
            for errMsg in doctorResult.errors {
                checks.append(Check(name: "device_error", status: "fail", message: errMsg))
            }
        }

        // Target app diagnostics (--target-app)
        var targetInfo: TargetInfo? = nil
        if let target = targetApp {
            let resolvedPid: Int?
            let resolvedBundle: String?

            if target.hasSuffix(".app") {
                // Path — extract bundle ID from Info.plist
                let plistPath = target + "/Contents/Info.plist"
                if let plist = NSDictionary(contentsOfFile: plistPath),
                   let bid = plist["CFBundleIdentifier"] as? String {
                    resolvedBundle = bid
                    resolvedPid = AXClient.resolvePID(bundleId: bid)
                } else {
                    resolvedBundle = nil
                    resolvedPid = nil
                    checks.append(Check(
                        name: "target_resolve",
                        status: "fail",
                        message: "Cannot read bundle ID from \(target)",
                        fix: "Provide a valid .app path or bundle ID"
                    ))
                }
            } else {
                resolvedBundle = target
                resolvedPid = AXClient.resolvePID(bundleId: target)
            }

            if let pid = resolvedPid {
                // AX tree probe
                let root = AXClient.appElement(pid: pid)
                let tree = AXClient.walkTree(element: root)
                let nodes = AXClient.flattenTree(tree)
                let axOk = !nodes.isEmpty
                checks.append(Check(
                    name: "target_ax_tree",
                    status: axOk ? "pass" : "warn",
                    message: axOk ? "AX tree accessible (\(nodes.count) elements)" : "AX tree empty — target may need Accessibility permission",
                    fix: axOk ? nil : "Grant target app Accessibility access in System Settings > Privacy & Security > Accessibility"
                ))

                // Screenshot probe
                let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
                let targetWindows = windows.filter { ($0[kCGWindowOwnerPID as String] as? Int) == Int(pid) }
                let hasWindow = !targetWindows.isEmpty
                checks.append(Check(
                    name: "target_screenshot",
                    status: hasWindow ? "pass" : "warn",
                    message: hasWindow ? "Target has \(targetWindows.count) on-screen window(s)" : "No on-screen windows for target — screenshot may fail",
                    fix: hasWindow ? nil : "Make sure target app has a visible window"
                ))

                // Action probe — try to find an interactive element
                let interactive = nodes.filter { $0.isInteractive }
                checks.append(Check(
                    name: "target_interactive",
                    status: !interactive.isEmpty ? "pass" : "warn",
                    message: !interactive.isEmpty ? "\(interactive.count) interactive elements found" : "No interactive elements — buttons/fields may not be exposed",
                    fix: !interactive.isEmpty ? nil : "Target app may not expose AX actions for its UI elements"
                ))
            } else if resolvedBundle != nil {
                checks.append(Check(
                    name: "target_running",
                    status: "fail",
                    message: "Target app not running: \(resolvedBundle!)",
                    fix: "Launch the app first: open -a '\(resolvedBundle!)'"
                ))
            }

            // Code signing check
            var signed = false
            var identity: String? = nil
            if let bundle = resolvedBundle, let pid = resolvedPid {
                let appPath = NSWorkspace.shared.runningApplications
                    .first(where: { $0.processIdentifier == pid })?.bundleURL?.path
                if let path = appPath {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
                    proc.arguments = ["--display", "--verbose=2", path]
                    let pipe = Pipe()
                    proc.standardError = pipe
                    try? proc.run()
                    proc.waitUntilExit()
                    let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    signed = proc.terminationStatus == 0
                    if let range = output.range(of: "Authority=") {
                        identity = String(output[range.upperBound...].prefix(while: { $0 != "\n" }))
                    }
                    let isAdHoc = output.contains("Signature=adhoc")
                    if isAdHoc {
                        checks.append(Check(
                            name: "target_signing",
                            status: "warn",
                            message: "Target is ad-hoc signed — TCC identity changes on each rebuild",
                            fix: "Sign with a stable identity to keep TCC permissions across rebuilds"
                        ))
                    } else {
                        checks.append(Check(
                            name: "target_signing",
                            status: signed ? "pass" : "warn",
                            message: signed ? "Target signed: \(identity ?? "unknown")" : "Target unsigned — TCC may not persist",
                            fix: signed ? nil : "Sign the app with a Developer ID or development certificate"
                        ))
                    }
                }
                targetInfo = TargetInfo(bundleId: bundle, pid: Int(pid), signed: signed, identity: identity)
            } else {
                targetInfo = TargetInfo(bundleId: resolvedBundle, pid: nil, signed: false, identity: nil)
            }
        }

        let allPass = checks.allSatisfy { $0.status == "pass" }
        let result = DoctorResult(checks: checks, allPass: allPass, target: targetInfo)

        if globals.useJson {
            print(Output.json(result))
        } else {
            for check in checks {
                let icon = check.status == "pass" ? "✓" : (check.status == "warn" ? "⚠" : "✗")
                print("\(icon) \(check.message)")
                if let fix = check.fix {
                    print("  fix: \(fix)")
                }
            }
            if let ti = targetInfo {
                print("\nTarget: \(ti.bundleId ?? "unknown") (PID: \(ti.pid.map(String.init) ?? "not running"), signed: \(ti.signed))")
            }
        }
    }
}

// MARK: - Connect

struct ConnectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "connect", abstract: "Connect to a macOS app, iOS Simulator, vphone VM, or physical iOS device")

    @OptionGroup var globals: GlobalOptions

    @Option(name: .long, help: "Process ID")
    var pid: Int?

    @Option(name: .long, help: "Bundle identifier")
    var bundleId: String?

    @Option(name: .long, help: "Connect to iOS Simulator (optional UDID, omit for auto-detect)")
    var simulator: String?

    @Option(name: .long, help: "Simulator UDID (alias for --simulator)")
    var udid: String?

    @Flag(name: .long, help: "Enable simulator mode (auto-detect booted device)")
    var sim = false

    @Flag(name: .long, help: "Connect via iPhone Mirroring (real device)")
    var mirror = false

    @Option(name: .long, help: "Connect to vphone iOS VM (VM name, or 'auto' for auto-detect)")
    var vphone: String?

    @Flag(name: .long, help: "Connect to physical iOS device via USB (auto-detect)")
    var device = false

    @Option(name: .long, help: "Connect to specific physical iOS device by UDID")
    var deviceUdid: String?

    struct ConnectResult: Codable {
        let connected: Bool
        let pid: Int?
        let bundleId: String?
        let connectedAt: String
        let mode: String?
        let simulatorUDID: String?
        let simulatorDeviceType: String?
        var windowID: Int? = nil
        var backgroundAvailable: Bool? = nil
    }

    func run() throws {
        let now = ISO8601DateFormatter().string(from: Date())
        let store = SessionStore()

        if mirror {
            try connectMirror(store: store, now: now)
            return
        }

        if let vmName = vphone {
            try connectVphone(store: store, now: now, vmName: vmName)
            return
        }

        if device || deviceUdid != nil {
            try connectDevice(store: store, now: now)
            return
        }

        if sim || simulator != nil || udid != nil {
            try connectSimulator(store: store, now: now)
            return
        }

        guard AXClient.isTrusted() else {
            Output.printError(code: "AX_NOT_TRUSTED", message: "Accessibility permission not granted",
                            hint: "Grant access in System Settings > Privacy & Security > Accessibility", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let resolvedPid: Int
        let resolvedBundleId: String?

        if let p = pid {
            guard AXClient.isProcessRunning(pid: p) else {
                Output.printError(code: "APP_NOT_RUNNING", message: "No running process with PID: \(p)",
                                hint: "Check with: ps -p \(p)", useJson: globals.useJson)
                throw ExitCode(2)
            }
            resolvedPid = p
            resolvedBundleId = bundleId ?? NSRunningApplication(processIdentifier: pid_t(p))?.bundleIdentifier
        } else if let bid = bundleId {
            guard let p = AXClient.resolvePID(bundleId: bid) else {
                Output.printError(code: "APP_NOT_FOUND", message: "No running app with bundle ID: \(bid)",
                                hint: "Launch the app first, or use --pid", useJson: globals.useJson)
                throw ExitCode(2)
            }
            resolvedPid = p
            resolvedBundleId = bid
        } else {
            Output.printError(code: "INVALID_ARGS", message: "Must specify --pid, --bundle-id, --sim, --vphone, or --device",
                            hint: "Example: agent-swift connect --bundle-id com.apple.TextEdit\n  or:     agent-swift connect --sim\n  or:     agent-swift connect --vphone <name>\n  or:     agent-swift connect --device", useJson: globals.useJson)
            throw ExitCode(2)
        }

        var session = SessionData.empty
        session.pid = resolvedPid
        session.bundleId = resolvedBundleId
        session.connectedAt = now

        // Resolve CGWindowID for background input delivery
        if let wid = EventStamping.resolveWindowID(pid: resolvedPid) {
            session.windowID = Int(wid)
        }

        try store.save(session)

        let result = ConnectResult(connected: true, pid: resolvedPid, bundleId: resolvedBundleId,
                                   connectedAt: now, mode: "desktop", simulatorUDID: nil, simulatorDeviceType: nil,
                                   windowID: session.windowID,
                                   backgroundAvailable: SkyLightBridge.shared.isAvailable && session.windowID != nil)

        if globals.useJson {
            print(Output.json(result))
        } else {
            print("Connected to PID \(resolvedPid)" + (resolvedBundleId.map { " (\($0))" } ?? ""))
        }
    }

    private func connectSimulator(store: SessionStore, now: String) throws {
        guard SimulatorBridge.isSimulatorRunning() else {
            Output.printError(code: "SIM_APP_NOT_RUNNING", message: "Simulator.app is not running",
                            hint: "Open Simulator: open -a Simulator", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Resolve the simulator UDID — use short timeout to avoid hangs
        let resolvedUdid: String
        let resolvedName: String?
        if let providedUdid = udid ?? simulator, !providedUdid.isEmpty {
            // User provided UDID — trust it, quick-check if booted
            resolvedUdid = providedUdid
            let (listOut, listExit) = SimulatorBridge.runSimctl(
                ["list", "devices", "booted", "-j"], timeout: 10)
            if listExit == 0, let data = listOut.data(using: .utf8),
               let devices = try? SimulatorBridge.parseDeviceList(data),
               let device = devices.first(where: { $0.udid == providedUdid }) {
                resolvedName = device.name
                if !device.isBooted {
                    Output.printError(code: "SIM_NOT_BOOTED",
                                    message: "Simulator device is not booted: \(providedUdid)",
                                    hint: "Boot this device: xcrun simctl boot \(providedUdid)",
                                    useJson: globals.useJson)
                    throw ExitCode(2)
                }
            } else {
                // simctl timed out or device not in booted list — proceed anyway
                resolvedName = nil
            }
        } else {
            // Auto-detect booted device with short timeout
            let (listOut, listExit) = SimulatorBridge.runSimctl(
                ["list", "devices", "booted", "-j"], timeout: 10)
            guard listExit == 0, let data = listOut.data(using: .utf8),
                  let devices = try? SimulatorBridge.parseDeviceList(data),
                  let booted = devices.first(where: { $0.isBooted }) else {
                Output.printError(code: "SIM_NO_BOOTED",
                                message: "No booted iOS Simulator found (or simctl timed out)",
                                hint: "Boot a simulator: xcrun simctl boot <udid>",
                                useJson: globals.useJson)
                throw ExitCode(2)
            }
            resolvedUdid = booted.udid
            resolvedName = booted.name
        }

        // Best-effort accessibility enablement (10s timeout)
        let idb = IdbBridge(udid: resolvedUdid)
        try? idb.enableAccessibility()

        let simPid = AXClient.resolvePID(bundleId: "com.apple.iphonesimulator")

        var session = SessionData.empty
        session.pid = simPid
        session.bundleId = "com.apple.iphonesimulator"
        session.connectedAt = now
        session.simulatorUDID = resolvedUdid
        session.simulatorDeviceType = resolvedName

        try store.save(session)

        if let app = simPid.flatMap({ NSRunningApplication(processIdentifier: pid_t($0)) }) {
            app.activate()
        }

        let result = ConnectResult(connected: true, pid: simPid, bundleId: "com.apple.iphonesimulator",
                                   connectedAt: now, mode: "simulator",
                                   simulatorUDID: resolvedUdid, simulatorDeviceType: resolvedName)

        if globals.useJson {
            print(Output.json(result))
        } else {
            print("Connected to Simulator: \(resolvedName ?? resolvedUdid)")
        }
    }

    private func connectMirror(store: SessionStore, now: String) throws {
        guard MirrorBridge.isRunning() else {
            Output.printError(code: "MIRROR_NOT_RUNNING", message: "iPhone Mirroring is not running",
                            hint: "Open iPhone Mirroring: open -a 'iPhone Mirroring'", useJson: globals.useJson)
            throw ExitCode(2)
        }

        guard AXClient.isTrusted() else {
            Output.printError(code: "AX_NOT_TRUSTED", message: "Accessibility permission not granted",
                            hint: "Grant access in System Settings > Privacy & Security > Accessibility", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let mirrorPid = AXClient.resolvePID(bundleId: MirrorBridge.bundleId)

        var session = SessionData.empty
        session.pid = mirrorPid
        session.bundleId = MirrorBridge.bundleId
        session.connectedAt = now
        session.mirrorMode = true

        if let pid = mirrorPid, let wid = EventStamping.resolveWindowID(pid: pid) {
            session.windowID = Int(wid)
        }

        try store.save(session)

        if let app = mirrorPid.flatMap({ NSRunningApplication(processIdentifier: pid_t($0)) }) {
            app.activate()
        }

        let result = ConnectResult(connected: true, pid: mirrorPid, bundleId: MirrorBridge.bundleId,
                                   connectedAt: now, mode: "mirror",
                                   simulatorUDID: nil, simulatorDeviceType: nil)

        if globals.useJson {
            print(Output.json(result))
        } else {
            print("Connected via iPhone Mirroring")
        }
    }

    private func connectDevice(store: SessionStore, now: String) throws {
        let bridge: DeviceBridge
        do {
            if let providedUdid = deviceUdid {
                bridge = try DeviceBridge.connect(udid: providedUdid)
            } else {
                bridge = try DeviceBridge.autoDetect()
            }
        } catch let error as DeviceError {
            Output.printError(code: error.code, message: error.description,
                            hint: error.hint, useJson: globals.useJson)
            throw ExitCode(2)
        }

        var transport = "dtx"
        if let _ = try? bridge.listElements() {
            transport = "dtx"
        } else if DeviceWDA(udid: bridge.udid).status() {
            transport = "wda"
        }

        var session = SessionData.empty
        session.connectedAt = now
        session.deviceUDID = bridge.udid
        session.deviceTransport = transport

        try store.save(session)

        let result = ConnectResult(connected: true, pid: nil, bundleId: nil,
                                   connectedAt: now, mode: "device",
                                   simulatorUDID: nil, simulatorDeviceType: nil)

        if globals.useJson {
            print(Output.json(result))
        } else {
            print("Connected to iOS device: \(bridge.udid)")
            print("Transport: \(transport)")
        }
    }

    private func connectVphone(store: SessionStore, now: String, vmName: String) throws {
        let bridge: VphoneBridge
        do {
            if vmName == "auto" {
                bridge = try VphoneBridge.autoDetect()
            } else {
                bridge = VphoneBridge(vmName: vmName)
            }
        } catch let error as VphoneError {
            Output.printError(code: error.code, message: error.description,
                            hint: error.hint, useJson: globals.useJson)
            throw ExitCode(2)
        }

        guard bridge.isAvailable() else {
            Output.printError(code: "VPHONE_SOCKET_NOT_FOUND", message: "vphone socket not found: \(bridge.socketPath)",
                            hint: "Check VM is running: ls ~/.vphone/VMs/*/vphone.sock", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Discover VM IP for VNC taps (socket tap broken in iOS 26)
        if !globals.useJson {
            print("Discovering VM IP for VNC tap support...")
        }
        let vmIP = VphoneBridge.discoverVMIP()

        var session = SessionData.empty
        session.connectedAt = now
        session.vphoneVM = bridge.vmName
        session.vphoneSocket = bridge.socketPath
        session.vphoneIP = vmIP

        try store.save(session)

        let result = ConnectResult(connected: true, pid: nil, bundleId: nil,
                                   connectedAt: now, mode: "vphone",
                                   simulatorUDID: nil, simulatorDeviceType: nil)

        if globals.useJson {
            print(Output.json(result))
        } else {
            print("Connected to vphone VM: \(bridge.vmName)")
            if let ip = vmIP {
                print("VM IP: \(ip) (VNC taps enabled)")
            } else {
                print("⚠ VM IP not found — tap/click will not work. Screenshot and keys work.")
            }
        }
    }
}

// MARK: - Disconnect

struct DisconnectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "disconnect", abstract: "Disconnect from the connected app")

    @OptionGroup var globals: GlobalOptions

    func run() throws {
        let store = SessionStore()
        try store.clear()
        if globals.useJson {
            print(Output.json(["disconnected": true]))
        } else {
            print("Disconnected")
        }
    }
}

// MARK: - Status

struct StatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Show connection status")

    @OptionGroup var globals: GlobalOptions

    struct StatusResult: Codable {
        let connected: Bool
        let pid: Int?
        let bundleId: String?
        let connectedAt: String?
        let refs: Int
        let mode: String?
        let simulatorUDID: String?
        let simulatorDeviceType: String?
        var windowID: Int? = nil
        var backgroundAvailable: Bool? = nil
    }

    func run() throws {
        let session = SessionStore().load()
        let mode: String? = session.isConnected ? (session.isDeviceMode ? "device" : session.isVphoneMode ? "vphone" : session.isMirrorMode ? "mirror" : session.isSimulatorMode ? "simulator" : "desktop") : nil
        let isDesktop = mode == "desktop"
        let result = StatusResult(
            connected: session.isConnected,
            pid: session.pid,
            bundleId: session.bundleId,
            connectedAt: session.connectedAt,
            refs: session.refs.count,
            mode: mode,
            simulatorUDID: session.simulatorUDID,
            simulatorDeviceType: session.simulatorDeviceType,
            windowID: isDesktop ? session.windowID : nil,
            backgroundAvailable: isDesktop ? (SkyLightBridge.shared.isAvailable && session.windowID != nil) : nil
        )

        if globals.useJson {
            print(Output.json(result))
        } else {
            if session.isConnected {
                if session.isVphoneMode {
                    print("Connected to vphone VM: \(session.vphoneVM ?? "unknown")")
                    if let socket = session.vphoneSocket {
                        print("Socket: \(socket)")
                    }
                } else if session.isDeviceMode {
                    print("Connected to iOS device: \(session.deviceUDID ?? "unknown")")
                    print("Transport: \(session.deviceTransport ?? "auto")")
                } else if session.isMirrorMode {
                    print("Connected via iPhone Mirroring")
                } else if session.isSimulatorMode {
                    print("Connected to Simulator: \(session.simulatorDeviceType ?? session.simulatorUDID ?? "unknown")")
                    print("UDID: \(session.simulatorUDID ?? "unknown")")
                } else {
                    print("Connected to PID \(session.pid!)" + (session.bundleId.map { " (\($0))" } ?? ""))
                }
                print("Since: \(session.connectedAt ?? "unknown")")
                print("Refs: \(session.refs.count)")
            } else {
                print("Not connected")
            }
        }
    }
}

// MARK: - Snapshot

struct SnapshotCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "snapshot", abstract: "Capture element tree with refs")

    @OptionGroup var globals: GlobalOptions

    @Flag(name: .shortAndLong, help: "Interactive elements only")
    var interactive = false

    @Flag(name: .long, help: "Include off-screen and clipped elements")
    var all = false

    @Flag(name: .long, help: "Exclude elements with nil or off-screen bounds")
    var visibleOnly = false

    @Flag(name: .long, help: "Exclude elements with zero width or height")
    var nonzeroBounds = false

    @Option(name: .long, help: "Filter by AX role (e.g. AXButton or button)")
    var role: String?

    @Flag(name: .long, help: "Only window children (exclude menu bar, app-level items)")
    var windowOnly = false

    @Option(name: .long, help: "Comma-separated fields to include (ref,type,label,role,identifier,help,enabled,focused,bounds)")
    var fields: String?

    @Flag(name: .long, help: "Output one JSON object per line (NDJSON)")
    var ndjson = false

    static let validFields: Set<String> = ["ref", "type", "label", "role", "identifier", "help", "enabled", "focused", "bounds"]

    /// Parse and validate --fields; returns nil if no filtering requested
    func resolveFieldSet() throws -> Set<String>? {
        guard let fieldsStr = fields else { return nil }
        let requested = Set(fieldsStr.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) })
        let invalid = requested.subtracting(Self.validFields)
        if !invalid.isEmpty {
            Output.printError(code: "INVALID_INPUT",
                            message: "Invalid field(s): \(invalid.sorted().joined(separator: ", "))",
                            hint: "Valid fields: \(Self.validFields.sorted().joined(separator: ", "))",
                            useJson: globals.useJson || ndjson)
            throw ExitCode(2)
        }
        return requested.union(["ref"])
    }

    func run() throws {
        let store = SessionStore()
        var session = store.load()

        guard session.isConnected else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Validate --fields if provided
        let fieldSet = try resolveFieldSet()

        if session.isVphoneMode {
            try snapshotVphone(store: store, session: &session)
            return
        }

        if session.isDeviceMode, let udid = session.deviceUDID {
            try snapshotDevice(store: store, session: &session, udid: udid)
            return
        }

        if session.isSimulatorMode, let udid = session.simulatorUDID {
            try snapshotSimulator(store: store, session: &session, udid: udid)
            return
        }

        guard let pid = session.pid else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        guard AXClient.isProcessRunning(pid: pid) else {
            Output.printError(code: "APP_NOT_RUNNING", message: "Target app (PID \(pid)) is no longer running",
                            hint: "Reconnect with: agent-swift connect", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let root = AXClient.appElement(pid: pid)
        let tree = AXClient.walkTree(element: root)
        var allNodes = AXClient.flattenTree(tree)

        if interactive {
            allNodes = allNodes.filter { $0.isInteractive }
        }

        if visibleOnly {
            allNodes = allNodes.filter { node in
                guard let pos = node.position, let sz = node.size else { return false }
                return sz.width > 0 && sz.height > 0 && pos.x >= 0 && pos.y >= 0
            }
        }

        if nonzeroBounds {
            allNodes = allNodes.filter { node in
                guard let sz = node.size else { return false }
                return sz.width > 0 && sz.height > 0
            }
        }

        if let roleFilter = role {
            let lowerFilter = roleFilter.lowercased()
            allNodes = allNodes.filter { node in
                node.role.lowercased() == lowerFilter ||
                node.displayType.lowercased() == lowerFilter
            }
        }

        if windowOnly {
            allNodes = allNodes.filter { node in
                // Exclude AXMenuBar, AXMenuBarItem, and AXApplication-level items
                // Keep only items that would be descendants of AXWindow
                let excludeRoles = Set(["AXMenuBar", "AXMenuBarItem", "AXApplication"])
                if excludeRoles.contains(node.role) { return false }
                return true
            }
        }

        var elements: [(ref: String, node: AXNode)] = []
        var refs: [String: SessionData.RefEntry] = [:]
        for (i, node) in allNodes.enumerated() {
            let ref = "e\(i + 1)"
            elements.append((ref: ref, node: node))
            refs[ref] = node.toRefEntry()
        }

        session.refs = refs
        session.lastSnapshotAt = ISO8601DateFormatter().string(from: Date())
        session.interactiveSnapshot = interactive

        // Refresh windowID on each snapshot (window may have changed since connect)
        if let wid = EventStamping.resolveWindowID(pid: pid) {
            session.windowID = Int(wid)
        }

        try store.save(session)

        if ndjson {
            print(SnapshotFormatter.formatNdjson(elements: elements, fields: fieldSet))
        } else if globals.useJson {
            print(SnapshotFormatter.formatJson(elements: elements, fields: fieldSet))
        } else {
            print(SnapshotFormatter.formatHuman(elements: elements, fields: fieldSet))
        }
    }

    private func snapshotSimulator(store: SessionStore, session: inout SessionData, udid: String) throws {
        var method = "idb"
        var allNodes: [AXNode] = []

        // Try idb first
        let idb = IdbBridge(udid: udid)
        do {
            let idbElements = try idb.describeAll(includeAll: all)
            var filtered = idbElements
            if interactive && !all {
                filtered = filtered.filter { $0.isInteractive }
            }
            allNodes = filtered.map { $0.toAXNode() }
            method = "idb"
        } catch {
            // idb failed — fall back to AX on Simulator.app
            let simAX = SimAXBridge(udid: udid)
            do {
                allNodes = try simAX.describeAll(interactive: interactive && !all)
                method = "ax"
            } catch let axError as SimulatorError {
                // Both idb and AX failed
                Output.printError(code: "SIM_SNAPSHOT_FAILED",
                                message: "Snapshot failed via idb (\(error)) and AX (\(axError))",
                                hint: "Ensure Simulator.app is running and Accessibility is trusted",
                                useJson: globals.useJson)
                throw ExitCode(2)
            }
        }

        var elements: [(ref: String, node: AXNode)] = []
        var refs: [String: SessionData.RefEntry] = [:]
        for (i, node) in allNodes.enumerated() {
            let ref = "e\(i + 1)"
            elements.append((ref: ref, node: node))
            refs[ref] = node.toRefEntry()
        }

        session.refs = refs
        session.lastSnapshotAt = ISO8601DateFormatter().string(from: Date())
        session.interactiveSnapshot = interactive
        session.snapshotMethod = method
        try store.save(session)

        let simFieldSet = try resolveFieldSet()
        if ndjson {
            print(SnapshotFormatter.formatNdjson(elements: elements, fields: simFieldSet))
        } else if globals.useJson {
            print(SnapshotFormatter.formatJson(elements: elements, method: method, fields: simFieldSet))
        } else {
            if method == "ax" {
                print("(using AX fallback — idb unavailable)")
            }
            print(SnapshotFormatter.formatHuman(elements: elements, fields: simFieldSet))
        }
    }

    private func snapshotDevice(store: SessionStore, session: inout SessionData, udid: String) throws {
        let bridge = DeviceBridge(udid: udid)
        let deviceElements: [DeviceElement]
        do {
            deviceElements = try bridge.listElements()
        } catch let dtxError as DeviceError {
            // DTX failed — try WDA fallback
            let wda = DeviceWDA(udid: udid)
            do {
                deviceElements = try wda.listElements()
                session.deviceTransport = "wda"
                try store.save(session)
            } catch let wdaError as WDAError {
                Output.printError(code: wdaError.code, message: wdaError.description,
                                hint: wdaError.hint, useJson: globals.useJson)
                throw ExitCode(2)
            } catch {
                Output.printError(code: dtxError.code, message: dtxError.description,
                                hint: dtxError.hint, useJson: globals.useJson)
                throw ExitCode(2)
            }
        }

        var allElements = deviceElements
        if interactive {
            allElements = allElements.filter { $0.enabled && ($0.role != nil || $0.label != nil) }
        }

        var refs: [String: SessionData.RefEntry] = [:]
        var elements: [(ref: String, node: AXNode)] = []

        for (i, el) in allElements.enumerated() {
            let ref = "e\(i)"
            let bounds: SessionData.RefEntry.Bounds? = el.frame.map {
                SessionData.RefEntry.Bounds(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
            }
            refs[ref] = SessionData.RefEntry(
                role: el.role ?? "unknown",
                label: el.label,
                identifier: el.identifier,
                enabled: el.enabled,
                focused: false,
                bounds: bounds,
                actions: el.identifier != nil ? ["AXPress"] : []
            )

            let node = AXNode(
                role: el.role ?? "unknown", subrole: nil,
                title: el.label, axDescription: nil, value: el.value,
                identifier: el.identifier, childStaticText: nil,
                enabled: el.enabled, focused: false,
                position: el.frame.map { CGPoint(x: $0.x, y: $0.y) },
                size: el.frame.map { CGSize(width: $0.width, height: $0.height) },
                actions: el.identifier != nil ? ["AXPress"] : [],
                children: [])
            elements.append((ref, node))
        }

        session.refs = refs
        session.lastSnapshotAt = ISO8601DateFormatter().string(from: Date())
        session.interactiveSnapshot = interactive
        try store.save(session)

        let devFieldSet = try resolveFieldSet()
        if ndjson {
            print(SnapshotFormatter.formatNdjson(elements: elements, fields: devFieldSet))
        } else if globals.useJson {
            print(SnapshotFormatter.formatJson(elements: elements, fields: devFieldSet))
        } else {
            print(SnapshotFormatter.formatHuman(elements: elements, fields: devFieldSet))
        }
    }

    private func snapshotVphone(store: SessionStore, session: inout SessionData) throws {
        guard let vmName = session.vphoneVM else {
            Output.printError(code: "NOT_CONNECTED", message: "No vphone VM in session",
                            hint: "Run: agent-swift connect --vphone <name>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let bridge = VphoneBridge(vmName: vmName, socketPath: session.vphoneSocket, vmIP: session.vphoneIP)

        // Take screenshot as the snapshot evidence
        let screenshotPath = "/tmp/agent-swift-vphone-snapshot.png"
        do {
            try bridge.screenshot(to: screenshotPath)
        } catch let error as VphoneError {
            Output.printError(code: error.code, message: error.description,
                            hint: error.hint, useJson: globals.useJson)
            throw ExitCode(2)
        }

        // vphone has no AX tree — create a single screen-level ref
        let screenNode = AXNode(
            role: "AXScreen", subrole: nil, title: "vphone screen", axDescription: nil, value: nil,
            identifier: "vphone-screen", childStaticText: nil, enabled: true, focused: true,
            position: CGPoint(x: 0, y: 0),
            size: CGSize(width: VphoneBridge.screenWidth, height: VphoneBridge.screenHeight),
            actions: ["AXPress"], children: [])

        let elements: [(ref: String, node: AXNode)] = [("e0", screenNode)]
        let refs: [String: SessionData.RefEntry] = ["e0": screenNode.toRefEntry()]

        session.refs = refs
        session.lastSnapshotAt = ISO8601DateFormatter().string(from: Date())
        session.interactiveSnapshot = interactive
        try store.save(session)

        let vpFieldSet = try resolveFieldSet()
        if ndjson {
            print(SnapshotFormatter.formatNdjson(elements: elements, fields: vpFieldSet))
        } else if globals.useJson {
            print(SnapshotFormatter.formatJson(elements: elements, fields: vpFieldSet))
        } else {
            print("Screenshot: \(screenshotPath)")
            print(SnapshotFormatter.formatHuman(elements: elements, fields: vpFieldSet))
            print("Note: vphone has no AX tree. Use click x y for coordinate-based interaction.")
        }
    }
}

// MARK: - Press

struct PressCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "press", abstract: "Press element by ref")

    @OptionGroup var globals: GlobalOptions

    @Argument(help: "Element ref (e.g. @e1)")
    var ref: String

    @Flag(name: .long, help: "Use background PID delivery for CGEvent click fallback (no focus steal)")
    var background = false

    @Flag(name: .long, help: "Prefer AXPress over coordinate click (legacy behavior)")
    var preferAx = false

    struct PressResult: Codable {
        let pressed: String
        let success: Bool
        var delivery: String? = nil
        var method: String? = nil
    }

    func run() throws {
        let store = SessionStore()
        let session = store.load()

        guard session.isConnected else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let refKey = ref.hasPrefix("@") ? String(ref.dropFirst()) : ref
        guard let refEntry = session.refs[refKey] else {
            Output.printError(code: "ELEMENT_NOT_FOUND", message: "Element not found: \(ref)",
                            hint: "Re-run: agent-swift snapshot -i", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Dry-run: validate ref exists, report what would happen, skip action
        if globals.dryRun {
            struct DryRunResult: Codable {
                let command: String
                let ref: String
                let dryRun: Bool
                let refFound: Bool
                let bounds: SessionData.RefEntry.Bounds?
            }
            let result = DryRunResult(command: "press", ref: ref, dryRun: true,
                                       refFound: true, bounds: refEntry.bounds)
            if globals.useJson {
                print(Output.json(result))
            } else {
                print("[dry-run] Would press \(ref)")
            }
            return
        }

        if session.isVphoneMode {
            guard let bounds = refEntry.bounds else {
                Output.printError(code: "NO_BOUNDS", message: "Element \(ref) has no position",
                                hint: "Re-run: agent-swift snapshot -i", useJson: globals.useJson)
                throw ExitCode(2)
            }
            let center = CGPoint(x: bounds.x + bounds.width / 2, y: bounds.y + bounds.height / 2)
            let bridge = VphoneBridge(vmName: session.vphoneVM ?? "unknown", socketPath: session.vphoneSocket, vmIP: session.vphoneIP)
            do {
                try bridge.tap(x: center.x, y: center.y)
                if globals.useJson {
                    print(Output.json(PressResult(pressed: ref, success: true)))
                } else {
                    print("Pressed \(ref)")
                }
            } catch let error as VphoneError {
                Output.printError(code: error.code, message: error.description,
                                hint: error.hint, useJson: globals.useJson)
                throw ExitCode(2)
            }
            return
        }

        if session.isDeviceMode, let udid = session.deviceUDID {
            let bridge = DeviceBridge(udid: udid)
            let passcode = session.devicePasscode
            // Layer 1: WDA tap by label (most reliable for app UI / SwiftUI buttons)
            if let label = refEntry.label {
                do {
                    try bridge.wdaTap(label: label, passcode: passcode)
                    let result = PressResult(pressed: ref, success: true, method: "wda")
                    if globals.useJson { print(Output.json(result)) }
                    else { print("Pressed \(ref) (WDA)") }
                    return
                } catch {
                    // WDA failed — try HID tap
                }
            }
            // Layer 2: HID tap by coordinates (works on system dialogs, list rows)
            if let bounds = refEntry.bounds {
                let cx = (bounds.x + bounds.width / 2) / 414.0
                let cy = (bounds.y + bounds.height / 2) / 896.0
                do {
                    try bridge.hidTap(x: min(max(cx, 0), 1), y: min(max(cy, 0), 1))
                    let result = PressResult(pressed: ref, success: true, method: "hid")
                    if globals.useJson { print(Output.json(result)) }
                    else { print("Pressed \(ref) (HID tap)") }
                    return
                } catch {
                    // HID failed too
                }
            }
            Output.printError(code: "PRESS_FAILED", message: "All press methods failed for \(ref)",
                            hint: "Run: agent-swift wda-auth <passcode> to authorize WDA", useJson: globals.useJson)
            throw ExitCode(2)
        }

        if session.isSimulatorMode, let udid = session.simulatorUDID {
            guard let bounds = refEntry.bounds else {
                Output.printError(code: "NO_BOUNDS", message: "Element \(ref) has no position",
                                hint: "Re-run: agent-swift snapshot -i", useJson: globals.useJson)
                throw ExitCode(2)
            }
            let center = CGPoint(x: bounds.x + bounds.width / 2, y: bounds.y + bounds.height / 2)
            let idb = IdbBridge(udid: udid)
            do {
                try idb.tap(x: center.x, y: center.y)
                if globals.useJson {
                    print(Output.json(PressResult(pressed: ref, success: true)))
                } else {
                    print("Pressed \(ref)")
                }
                return
            } catch {
                // idb failed — fall through to CGEvent through Simulator window
            }
            let bridge = SimulatorBridge(udid: udid)
            do {
                try bridge.tap(x: center.x, y: center.y)
                if globals.useJson {
                    print(Output.json(PressResult(pressed: ref, success: true)))
                } else {
                    print("Pressed \(ref)")
                }
            } catch let error as SimulatorError {
                Output.printError(code: error.code, message: error.description,
                                hint: error.hint, useJson: globals.useJson)
                throw ExitCode(2)
            }
            return
        }

        guard let pid = session.pid else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        guard let _ = Int(String(refKey.dropFirst())) else {
            Output.printError(code: "INVALID_INPUT", message: "Invalid ref format: \(ref)",
                            hint: "Use @eN format (e.g. @e1)", useJson: globals.useJson)
            throw ExitCode(2)
        }
        let index = Int(String(refKey.dropFirst()))! - 1

        let root = AXClient.appElement(pid: pid)
        let useInteractive = session.interactiveSnapshot ?? false

        var elements: [AXUIElement] = []
        AXClient.collectElements(element: root, interactiveOnly: useInteractive, into: &elements)

        guard index >= 0 && index < elements.count else {
            Output.printError(code: "ELEMENT_NOT_FOUND", message: "Element \(ref) no longer exists (stale ref)",
                            hint: "Re-run: agent-swift snapshot -i", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let target = elements[index]
        var acted = false
        var pressMethod = "ax"
        let useBackground = background || session.isMirrorMode || ProcessInfo.processInfo.environment["AGENT_SWIFT_BACKGROUND"] == "1"

        // Default: prefer coordinate click (respects visual z-order for overlays)
        // --prefer-ax: use AXPress first (legacy behavior)
        if preferAx {
            // Legacy: AXPress first, coordinate click fallback
            acted = AXClient.performPress(element: target, actionName: "AXPress")
            if !acted {
                acted = AXClient.performPress(element: target, actionName: "AXConfirm")
            }
            pressMethod = "ax"

            if !acted {
                let tree = AXClient.walkTree(element: root)
                let allNodes = AXClient.flattenTree(tree)
                let nodes = useInteractive ? allNodes.filter { $0.isInteractive } : allNodes
                if index < nodes.count, let pos = nodes[index].position, let sz = nodes[index].size {
                    let center = CGPoint(x: pos.x + sz.width / 2, y: pos.y + sz.height / 2)
                    if useBackground, let wid = session.windowID, SkyLightBridge.shared.canPostToPid {
                        let focusGuard = FocusGuard()
                        acted = focusGuard.withSuppression(for: pid) {
                            EventStamping.backgroundClick(at: center, pid: pid, windowID: CGWindowID(wid))
                        }
                        pressMethod = "background"
                    } else {
                        if let app = NSRunningApplication(processIdentifier: pid_t(pid)) {
                            app.activate()
                            Thread.sleep(forTimeInterval: 0.1)
                        }
                        acted = AXClient.performClick(at: center)
                        pressMethod = "click"
                    }
                }
            }
        } else {
            // Default: coordinate click first (correct z-order for SwiftUI overlays)
            let tree = AXClient.walkTree(element: root)
            let allNodes = AXClient.flattenTree(tree)
            let nodes = useInteractive ? allNodes.filter { $0.isInteractive } : allNodes
            if index < nodes.count, let pos = nodes[index].position, let sz = nodes[index].size {
                let center = CGPoint(x: pos.x + sz.width / 2, y: pos.y + sz.height / 2)
                if useBackground, let wid = session.windowID, SkyLightBridge.shared.canPostToPid {
                    let focusGuard = FocusGuard()
                    acted = focusGuard.withSuppression(for: pid) {
                        EventStamping.backgroundClick(at: center, pid: pid, windowID: CGWindowID(wid))
                    }
                    pressMethod = "background"
                } else {
                    if let app = NSRunningApplication(processIdentifier: pid_t(pid)) {
                        app.activate()
                        Thread.sleep(forTimeInterval: 0.1)
                    }
                    acted = AXClient.performClick(at: center)
                    pressMethod = "click"
                }
            }

            // Fallback to AXPress if coordinate click failed (e.g., no bounds)
            if !acted {
                acted = AXClient.performPress(element: target, actionName: "AXPress")
                if !acted {
                    acted = AXClient.performPress(element: target, actionName: "AXConfirm")
                }
                pressMethod = "ax"
            }
        }

        if acted {
            if globals.useJson {
                print(Output.json(PressResult(pressed: ref, success: true, delivery: useBackground ? "background" : "foreground", method: pressMethod)))
            } else {
                print("Pressed \(ref)")
            }
        } else {
            Output.printError(code: "ACTION_NOT_SUPPORTED", message: "Cannot press \(ref)",
                            hint: "Pick a different target from snapshot", useJson: globals.useJson)
            throw ExitCode(2)
        }
    }
}

// MARK: - Ref Resolution Helper

struct ResolvedRef {
    let refKey: String
    let index: Int
    let element: AXUIElement
    let node: AXNode
}

func resolveRef(_ ref: String, session: SessionData, pid: Int, useJson: Bool) throws -> ResolvedRef {
    let refKey = ref.hasPrefix("@") ? String(ref.dropFirst()) : ref
    guard session.refs[refKey] != nil else {
        Output.printError(code: "ELEMENT_NOT_FOUND", message: "Element not found: \(ref)",
                        hint: "Re-run: agent-swift snapshot -i", useJson: useJson)
        throw ExitCode(2)
    }

    guard let _ = Int(String(refKey.dropFirst())) else {
        Output.printError(code: "INVALID_INPUT", message: "Invalid ref format: \(ref)",
                        hint: "Use @eN format (e.g. @e1)", useJson: useJson)
        throw ExitCode(2)
    }
    let index = Int(String(refKey.dropFirst()))! - 1

    let root = AXClient.appElement(pid: pid)
    let useInteractive = session.interactiveSnapshot ?? false

    var elements: [AXUIElement] = []
    AXClient.collectElements(element: root, interactiveOnly: useInteractive, into: &elements)

    guard index >= 0 && index < elements.count else {
        Output.printError(code: "ELEMENT_NOT_FOUND", message: "Element \(ref) no longer exists (stale ref)",
                        hint: "Re-run: agent-swift snapshot -i", useJson: useJson)
        throw ExitCode(2)
    }

    let tree = AXClient.walkTree(element: root)
    let allNodes = AXClient.flattenTree(tree)
    let nodes = useInteractive ? allNodes.filter { $0.isInteractive } : allNodes

    let node = index < nodes.count ? nodes[index] : AXNode(
        role: "AXUnknown", subrole: nil, title: nil, axDescription: nil, value: nil,
        identifier: nil, childStaticText: nil, enabled: false, focused: false,
        position: nil, size: nil, actions: [], children: [])

    return ResolvedRef(refKey: refKey, index: index, element: elements[index], node: node)
}

// MARK: - Fill

struct FillCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "fill", abstract: "Enter text into element by ref")

    @OptionGroup var globals: GlobalOptions

    @Argument(help: "Element ref (e.g. @e1)")
    var ref: String

    @Argument(help: "Text to enter")
    var text: String

    @Flag(name: .long, help: "Use background AX semantic delivery (no focus steal)")
    var background = false

    struct FillResult: Codable {
        let filled: String
        let text: String
        let success: Bool
        var delivery: String? = nil
    }

    func run() throws {
        let store = SessionStore()
        let session = store.load()

        guard session.isConnected else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Dry-run: validate ref exists, report what would happen, skip action
        if globals.dryRun {
            let refKey = ref.hasPrefix("@") ? String(ref.dropFirst()) : ref
            guard let refEntry = session.refs[refKey] else {
                Output.printError(code: "ELEMENT_NOT_FOUND", message: "Element not found: \(ref)",
                                hint: "Re-run: agent-swift snapshot -i", useJson: globals.useJson)
                throw ExitCode(2)
            }
            struct DryRunResult: Codable {
                let command: String
                let ref: String
                let text: String
                let dryRun: Bool
                let refFound: Bool
                let bounds: SessionData.RefEntry.Bounds?
            }
            let result = DryRunResult(command: "fill", ref: ref, text: text, dryRun: true,
                                       refFound: true, bounds: refEntry.bounds)
            if globals.useJson {
                print(Output.json(result))
            } else {
                print("[dry-run] Would fill \(ref) with \"\(text)\"")
            }
            return
        }

        if session.isSimulatorMode, let udid = session.simulatorUDID {
            let refKey = ref.hasPrefix("@") ? String(ref.dropFirst()) : ref
            guard let refEntry = session.refs[refKey] else {
                Output.printError(code: "ELEMENT_NOT_FOUND", message: "Element not found: \(ref)",
                                hint: "Re-run: agent-swift snapshot -i", useJson: globals.useJson)
                throw ExitCode(2)
            }

            // Check if idb is known broken (snapshot used AX fallback)
            let idbBroken = session.snapshotMethod == "ax"

            if !idbBroken {
                let idb = IdbBridge(udid: udid)
                do {
                    if let bounds = refEntry.bounds {
                        let center = CGPoint(x: bounds.x + bounds.width / 2, y: bounds.y + bounds.height / 2)
                        try idb.tap(x: center.x, y: center.y)
                        Thread.sleep(forTimeInterval: 0.3)
                    }
                    try idb.text(input: text)
                    if globals.useJson {
                        print(Output.json(FillResult(filled: ref, text: text, success: true)))
                    } else {
                        print("Filled \(ref) with \"\(text)\"")
                    }
                    return
                } catch {
                    // Fall through to CGEvent fallback
                }
            }

            // CGEvent fallback: tap via SimulatorBridge + type via CGEvent
            let simAX = SimAXBridge(udid: udid)
            do {
                let bridge = SimulatorBridge(udid: udid)
                if let bounds = refEntry.bounds {
                    let center = CGPoint(x: bounds.x + bounds.width / 2, y: bounds.y + bounds.height / 2)
                    try bridge.tap(x: center.x, y: center.y)
                    Thread.sleep(forTimeInterval: 0.3)
                }
                try simAX.typeViaCGEvent(text: text)
                if globals.useJson {
                    print(Output.json(FillResult(filled: ref, text: text, success: true)))
                } else {
                    print("Filled \(ref) with \"\(text)\" (via keystroke)")
                }
            } catch let axError {
                Output.printError(code: "SIM_FILL_FAILED",
                                message: "Fill failed: \(axError)",
                                hint: "Ensure Simulator.app is running", useJson: globals.useJson)
                throw ExitCode(2)
            }
            return
        }

        guard let pid = session.pid else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let resolved = try resolveRef(ref, session: session, pid: pid, useJson: globals.useJson)
        let useBackground = background || session.isMirrorMode || ProcessInfo.processInfo.environment["AGENT_SWIFT_BACKGROUND"] == "1"

        if useBackground {
            // Background fill: use AX semantic via EventStamping (replace mode)
            let focusGuard = FocusGuard()
            let (success, method) = focusGuard.withSuppression(for: pid) {
                EventStamping.backgroundType(text: text, pid: pid, focusElement: resolved.element, replace: true)
            }
            if success {
                if globals.useJson {
                    print(Output.json(FillResult(filled: ref, text: text, success: true, delivery: "background")))
                } else {
                    print("Filled \(ref) with \"\(text)\" [background/\(method)]")
                }
            } else {
                Output.printError(code: "FILL_FAILED", message: "Background fill failed for \(ref)",
                                hint: "Try without --background flag", useJson: globals.useJson)
                throw ExitCode(2)
            }
        } else {
            let success = AXClient.performFill(element: resolved.element, text: text)

            if success {
                if globals.useJson {
                    print(Output.json(FillResult(filled: ref, text: text, success: true, delivery: "foreground")))
                } else {
                    print("Filled \(ref) with \"\(text)\"")
                }
            } else {
                Output.printError(code: "ACTION_NOT_SUPPORTED", message: "Cannot fill \(ref)",
                                hint: "Element may not accept text input. Use a textfield or textarea.", useJson: globals.useJson)
                throw ExitCode(2)
            }
        }
    }
}

// MARK: - Get

struct GetCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "get", abstract: "Read element property by ref")

    @OptionGroup var globals: GlobalOptions

    @Argument(help: "Property: text, type, role, identifier, or attrs")
    var property: String

    @Argument(help: "Element ref (e.g. @e1)")
    var ref: String

    struct GetResult: Codable {
        let ref: String
        let property: String
        let value: String?
    }

    struct AttrsResult: Codable {
        let ref: String
        let role: String
        let type: String
        let label: String?
        let identifier: String?
        let help: String?
        let value: String?
        let enabled: Bool
        let focused: Bool
        let bounds: SessionData.RefEntry.Bounds?
        let actions: [String]
    }

    func run() throws {
        let store = SessionStore()
        let session = store.load()

        guard session.isConnected, let pid = session.pid else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let resolved = try resolveRef(ref, session: session, pid: pid, useJson: globals.useJson)
        let node = resolved.node

        switch property {
        case "text":
            let text = node.displayLabel
            if globals.useJson {
                print(Output.json(GetResult(ref: ref, property: "text", value: text)))
            } else {
                print(text ?? "")
            }
        case "type":
            let type = node.displayType
            if globals.useJson {
                print(Output.json(GetResult(ref: ref, property: "type", value: type)))
            } else {
                print(type)
            }
        case "role":
            if globals.useJson {
                print(Output.json(GetResult(ref: ref, property: "role", value: node.role)))
            } else {
                print(node.role)
            }
        case "identifier":
            if globals.useJson {
                print(Output.json(GetResult(ref: ref, property: "identifier", value: node.identifier)))
            } else {
                print(node.identifier ?? "")
            }
        case "help":
            let helpText = node.help
            if globals.useJson {
                print(Output.json(GetResult(ref: ref, property: "help", value: helpText)))
            } else {
                print(helpText ?? "")
            }
        case "attrs":
            let attrs = AttrsResult(
                ref: ref,
                role: node.role,
                type: node.displayType,
                label: node.displayLabel,
                identifier: node.identifier,
                help: node.help,
                value: node.value,
                enabled: node.enabled,
                focused: node.focused,
                bounds: node.bounds,
                actions: node.actions
            )
            if globals.useJson {
                print(Output.json(attrs))
            } else {
                print("role: \(node.role)")
                print("type: \(node.displayType)")
                if let label = node.displayLabel { print("label: \(label)") }
                if let id = node.identifier { print("identifier: \(id)") }
                if let hint = node.help { print("help: \(hint)") }
                if let val = node.value { print("value: \(val)") }
                print("enabled: \(node.enabled)")
                print("focused: \(node.focused)")
                if let b = node.bounds { print("bounds: \(b.x),\(b.y) \(b.width)x\(b.height)") }
                if !node.actions.isEmpty { print("actions: \(node.actions.joined(separator: ", "))") }
            }
        default:
            Output.printError(code: "INVALID_ARGS", message: "Unknown property: \(property)",
                            hint: "Use: text, type, role, identifier, help, or attrs", useJson: globals.useJson)
            throw ExitCode(2)
        }
    }
}

// MARK: - Find

struct FindCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "find",
        abstract: "Find element by locator",
        discussion: """
        Locators: role, text, identifier, label, value
        Actions: press, click, fill <text>, get [property]

        Single locator:
          agent-swift find text Save press
          agent-swift find role button

        Compound locators (AND logic):
          agent-swift find role button text Open press
          agent-swift find identifier myField text Hello fill "world"
        """)

    @OptionGroup var globals: GlobalOptions

    @Argument(parsing: .remaining,
              help: "Locator/value pairs followed by optional action: <locator> <value> [<locator> <value>...] [action] [actionArg]")
    var remaining: [String] = []

    struct FindResult: Codable {
        let ref: String
        let type: String
        let label: String?
        let identifier: String?
        let matchCount: Int?
    }

    struct FindActionResult: Codable {
        let found: String
        let action: String
        let success: Bool
        let matchCount: Int?
    }

    struct FindFillResult: Codable {
        let found: String
        let action: String
        let text: String
        let success: Bool
    }

    struct FindGetResult: Codable {
        let found: String
        let action: String
        let property: String
        let value: String
    }

    // Known locator names and action names for compound parsing
    static let locatorNames: Set<String> = ["role", "text", "identifier", "label", "value"]
    static let actionNames: Set<String> = ["press", "click", "fill", "get"]

    /// Parse remaining args into locator pairs + optional action + actionArg
    func parseCompoundArgs() -> (locatorPairs: [(String, String)], action: String?, actionArg: String?) {
        var locatorPairs: [(String, String)] = []
        var action: String? = nil
        var actionArg: String? = nil
        var i = 0
        let args = remaining

        while i < args.count {
            let current = args[i]
            if Self.locatorNames.contains(current) {
                // It's a locator — next arg is its value
                if i + 1 < args.count {
                    locatorPairs.append((current, args[i + 1]))
                    i += 2
                } else {
                    // Locator with no value — treat as error
                    break
                }
            } else if Self.actionNames.contains(current) {
                action = current
                if i + 1 < args.count {
                    actionArg = args[i + 1]
                }
                break
            } else if locatorPairs.isEmpty {
                // Backwards compat: first two args are locator value without compound
                if i + 1 < args.count {
                    locatorPairs.append((current, args[i + 1]))
                    i += 2
                } else {
                    break
                }
            } else {
                // Unknown token — could be an action
                action = current
                if i + 1 < args.count {
                    actionArg = args[i + 1]
                }
                break
            }
        }

        return (locatorPairs, action, actionArg)
    }

    /// Check if a node matches a single locator pair
    static func normalizeQuotes(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{2018}", with: "'")
         .replacingOccurrences(of: "\u{2019}", with: "'")
         .replacingOccurrences(of: "\u{201C}", with: "\"")
         .replacingOccurrences(of: "\u{201D}", with: "\"")
    }

    func nodeMatches(_ node: AXNode, locator: String, value: String) -> Bool {
        switch locator {
        case "role":
            return node.role == value || node.displayType == value
        case "text", "label":
            if let label = node.displayLabel {
                if label.contains(value) { return true }
                if Self.normalizeQuotes(label).contains(Self.normalizeQuotes(value)) { return true }
            }
            return false
        case "identifier":
            return node.identifier == value
        case "value":
            if let v = node.displayLabel {
                if v.contains(value) { return true }
                if Self.normalizeQuotes(v).contains(Self.normalizeQuotes(value)) { return true }
            }
            return false
        default:
            return false
        }
    }

    func run() throws {
        let store = SessionStore()
        let session = store.load()

        guard session.isConnected else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let parsed = parseCompoundArgs()
        let locatorPairs = parsed.locatorPairs
        let action = parsed.action
        let actionArg = parsed.actionArg

        guard !locatorPairs.isEmpty else {
            Output.printError(code: "INVALID_ARGS", message: "No locator specified",
                            hint: "Usage: agent-swift find <locator> <value> [action]\n  Locators: role, text, identifier, label, value\n  Actions: press, click, fill <text>, get [property]\n  Compound: find role button text Open press", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Validate locator names
        for (loc, _) in locatorPairs {
            if !Self.locatorNames.contains(loc) {
                var hint = "Use: role, text, identifier, label, or value"
                if loc == "label" || loc == "title" || loc == "name" {
                    hint = "Did you mean 'text'? Use: role, text, identifier, label, or value"
                } else if loc == "type" {
                    hint = "Did you mean 'role'? Use: role, text, identifier, label, or value"
                }
                Output.printError(code: "INVALID_ARGS", message: "Unknown locator: \(loc)",
                                hint: hint, useJson: globals.useJson)
                throw ExitCode(2)
            }
        }

        // Validate action name if provided
        if let action = action, !Self.actionNames.contains(action) {
            var hint = "Use: press, click, fill, or get"
            if action == "tap" {
                hint = "Did you mean 'press'? Use: press, click, fill, or get"
            }
            Output.printError(code: "INVALID_ARGS", message: "Unknown action: \(action)",
                            hint: hint, useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Device mode: use DTX accessibility
        if session.isDeviceMode, let udid = session.deviceUDID {
            try findDevice(store: store, session: session, udid: udid,
                          locatorPairs: locatorPairs, action: action, actionArg: actionArg)
            return
        }

        guard let pid = session.pid else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session (no PID)",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Walk tree to get nodes
        let root = AXClient.appElement(pid: pid)
        let tree = AXClient.walkTree(element: root)
        let allNodes = AXClient.flattenTree(tree)
        let useInteractive = session.interactiveSnapshot ?? false
        let nodes = useInteractive ? allNodes.filter { $0.isInteractive } : allNodes

        // Find ALL matching elements (compound AND logic)
        var matchIndices: [Int] = []
        for (i, node) in nodes.enumerated() {
            let matchesAll = locatorPairs.allSatisfy { (loc, val) in
                nodeMatches(node, locator: loc, value: val)
            }
            if matchesAll {
                matchIndices.append(i)
            }
        }

        guard let idx = matchIndices.first else {
            let desc = locatorPairs.map { "\($0.0)=\"\($0.1)\"" }.joined(separator: " AND ")
            Output.printError(code: "ELEMENT_NOT_FOUND", message: "No element matches \(desc)",
                            hint: "Re-run: agent-swift snapshot -i", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let matchedNode = nodes[idx]
        let matchedRef = "@e\(idx + 1)"
        let matchCount = matchIndices.count

        // If no chained action, just print the match
        guard let action = action else {
            if globals.useJson {
                print(Output.json(FindResult(ref: matchedRef, type: matchedNode.displayType,
                                            label: matchedNode.displayLabel, identifier: matchedNode.identifier,
                                            matchCount: matchCount)))
            } else {
                var line = "\(matchedRef) [\(matchedNode.displayType)]"
                if let label = matchedNode.displayLabel { line += " \"\(label)\"" }
                if let id = matchedNode.identifier { line += "  identifier=\(id)" }
                if matchCount > 1 { line += "  (\(matchCount) matches)" }
                print(line)
            }
            return
        }

        // Resolve AXUIElement for chained action
        var elements: [AXUIElement] = []
        AXClient.collectElements(element: root, interactiveOnly: useInteractive, into: &elements)

        guard idx < elements.count else {
            Output.printError(code: "ELEMENT_NOT_FOUND", message: "Element \(matchedRef) no longer exists",
                            hint: "Re-run: agent-swift snapshot -i", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let target = elements[idx]

        switch action {
        case "press":
            var acted = AXClient.performPress(element: target, actionName: "AXPress")
            if !acted { acted = AXClient.performPress(element: target, actionName: "AXConfirm") }
            // Fallback: CGEvent click when AXPress/AXConfirm fail (SwiftUI NavigationLink)
            if !acted, let pos = matchedNode.position, let sz = matchedNode.size {
                let center = CGPoint(x: pos.x + sz.width / 2, y: pos.y + sz.height / 2)
                if let app = NSRunningApplication(processIdentifier: pid_t(pid)) {
                    app.activate()
                    Thread.sleep(forTimeInterval: 0.1)
                }
                acted = AXClient.performClick(at: center)
            }
            if acted {
                if globals.useJson {
                    print(Output.json(FindActionResult(found: matchedRef, action: "press", success: true, matchCount: matchCount)))
                } else {
                    print("Found \(matchedRef) → pressed")
                }
            } else {
                Output.printError(code: "ACTION_NOT_SUPPORTED", message: "Cannot press \(matchedRef)",
                                hint: "Pick a different target", useJson: globals.useJson)
                throw ExitCode(2)
            }
        case "click":
            guard let pos = matchedNode.position, let sz = matchedNode.size else {
                Output.printError(code: "NO_BOUNDS", message: "Element \(matchedRef) has no position/size",
                                hint: "Element may be offscreen", useJson: globals.useJson)
                throw ExitCode(2)
            }
            let center = CGPoint(x: pos.x + sz.width / 2, y: pos.y + sz.height / 2)
            if let app = NSRunningApplication(processIdentifier: pid_t(pid)) {
                app.activate()
                Thread.sleep(forTimeInterval: 0.1)
            }
            if AXClient.performClick(at: center) {
                if globals.useJson {
                    print(Output.json(FindActionResult(found: matchedRef, action: "click", success: true, matchCount: matchCount)))
                } else {
                    print("Found \(matchedRef) → clicked at (\(Int(center.x)), \(Int(center.y)))")
                }
            } else {
                Output.printError(code: "CLICK_FAILED", message: "Failed to click \(matchedRef)",
                                hint: "Ensure Accessibility permission is granted", useJson: globals.useJson)
                throw ExitCode(2)
            }
        case "fill":
            guard let text = actionArg else {
                Output.printError(code: "INVALID_ARGS", message: "fill requires text argument",
                                hint: "Example: agent-swift find identifier \"field\" fill \"text\"", useJson: globals.useJson)
                throw ExitCode(2)
            }
            let success = AXClient.performFill(element: target, text: text)
            if success {
                if globals.useJson {
                    print(Output.json(FindFillResult(found: matchedRef, action: "fill", text: text, success: true)))
                } else {
                    print("Found \(matchedRef) → filled with \"\(text)\"")
                }
            } else {
                Output.printError(code: "ACTION_NOT_SUPPORTED", message: "Cannot fill \(matchedRef)",
                                hint: "Element may not accept text input", useJson: globals.useJson)
                throw ExitCode(2)
            }
        case "get":
            let prop = actionArg ?? "text"
            let val: String?
            switch prop {
            case "text": val = matchedNode.displayLabel
            case "type": val = matchedNode.displayType
            case "role": val = matchedNode.role
            case "identifier": val = matchedNode.identifier
            default: val = matchedNode.displayLabel
            }
            if globals.useJson {
                print(Output.json(FindGetResult(found: matchedRef, action: "get", property: prop, value: val ?? "")))
            } else {
                print(val ?? "")
            }
        default:
            Output.printError(code: "INVALID_ARGS", message: "Unknown action: \(action)",
                            hint: "Use: press, click, fill, or get", useJson: globals.useJson)
            throw ExitCode(2)
        }
    }

    private func findDevice(store: SessionStore, session: SessionData, udid: String,
                           locatorPairs: [(String, String)], action: String?, actionArg: String?) throws {
        let bridge = DeviceBridge(udid: udid)
        let passcode = session.devicePasscode
        let deviceElements: [DeviceElement]
        do {
            deviceElements = try bridge.listElements()
        } catch {
            Output.printError(code: "DEVICE_AX_UNAVAILABLE", message: "Cannot read device accessibility tree",
                            hint: "Ensure the device is unlocked and Developer Mode is enabled", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let nodes: [AXNode] = deviceElements.map { el in
            AXNode(role: el.role ?? "unknown", subrole: nil,
                   title: el.label, axDescription: nil, value: el.value,
                   identifier: el.identifier, childStaticText: nil,
                   enabled: el.enabled, focused: false,
                   position: el.frame.map { CGPoint(x: $0.x, y: $0.y) },
                   size: el.frame.map { CGSize(width: $0.width, height: $0.height) },
                   actions: el.identifier != nil ? ["AXPress"] : [],
                   children: [])
        }

        var matchIndices: [Int] = []
        for (i, node) in nodes.enumerated() {
            let matchesAll = locatorPairs.allSatisfy { (loc, val) in
                nodeMatches(node, locator: loc, value: val)
            }
            if matchesAll { matchIndices.append(i) }
        }

        guard let idx = matchIndices.first else {
            let desc = locatorPairs.map { "\($0.0)=\"\($0.1)\"" }.joined(separator: " AND ")
            Output.printError(code: "ELEMENT_NOT_FOUND", message: "No element matches \(desc)",
                            hint: "Re-run: agent-swift snapshot -i", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let matchedNode = nodes[idx]
        let matchedRef = "@e\(idx)"
        let matchCount = matchIndices.count
        let matchedElement = deviceElements[idx]

        guard let action = action else {
            if globals.useJson {
                print(Output.json(FindResult(ref: matchedRef, type: matchedNode.displayType,
                                            label: matchedNode.displayLabel, identifier: matchedNode.identifier,
                                            matchCount: matchCount)))
            } else {
                var line = "\(matchedRef) [\(matchedNode.displayType)]"
                if let label = matchedNode.displayLabel { line += " \"\(label)\"" }
                if matchCount > 1 { line += "  (\(matchCount) matches)" }
                print(line)
            }
            return
        }

        switch action {
        case "press":
            // Layer 1: WDA tap by label (most reliable for SwiftUI buttons)
            if let label = matchedElement.label {
                do {
                    try bridge.wdaTap(label: label, passcode: passcode)
                    if globals.useJson {
                        print(Output.json(FindActionResult(found: matchedRef, action: "press", success: true, matchCount: matchCount)))
                    } else { print("Found \(matchedRef) → pressed (WDA)") }
                    return
                } catch {
                    // WDA failed — try HID
                }
            }
            // Layer 2: HID tap — no coordinates from DTX elements, so try DTX press
            if let label = matchedElement.label {
                do {
                    try bridge.pressElementByCaption(label)
                    if globals.useJson {
                        print(Output.json(FindActionResult(found: matchedRef, action: "press", success: true, matchCount: matchCount)))
                    } else { print("Found \(matchedRef) → pressed (DTX)") }
                    return
                } catch {
                    // DTX press also failed
                }
            }
            Output.printError(code: "PRESS_FAILED", message: "All press methods failed for \(matchedRef)",
                            hint: "Run: agent-swift wda-auth <passcode> to authorize WDA", useJson: globals.useJson)
            throw ExitCode(2)
        case "get":
            let prop = actionArg ?? "label"
            let val: String?
            switch prop {
            case "label", "text": val = matchedNode.displayLabel
            case "role", "type": val = matchedNode.role
            case "value": val = matchedNode.value as? String
            case "identifier": val = matchedNode.identifier
            default: val = matchedNode.displayLabel
            }
            if globals.useJson {
                print(Output.json(FindGetResult(found: matchedRef, action: "get", property: prop, value: val ?? "")))
            } else { print(val ?? "") }
        default:
            Output.printError(code: "ACTION_NOT_SUPPORTED", message: "\(action) is not supported in device mode",
                            hint: "Supported device actions: press, get", useJson: globals.useJson)
            throw ExitCode(2)
        }
    }
}

// MARK: - Screenshot

struct ScreenshotCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "screenshot", abstract: "Capture app screenshot")

    @OptionGroup var globals: GlobalOptions

    @Argument(help: "Output file path (default: /tmp/agent-swift-screenshot.png)")
    var path: String?

    struct ScreenshotResult: Codable {
        let path: String
        let success: Bool
        let mode: String?
    }

    func run() throws {
        let store = SessionStore()
        let session = store.load()

        guard session.isConnected else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let outputPath = path ?? "/tmp/agent-swift-screenshot.png"

        if session.isVphoneMode {
            let bridge = VphoneBridge(vmName: session.vphoneVM ?? "unknown", socketPath: session.vphoneSocket, vmIP: session.vphoneIP)
            do {
                try bridge.screenshot(to: outputPath)
                if globals.useJson {
                    print(Output.json(ScreenshotResult(path: outputPath, success: true, mode: "vphone")))
                } else {
                    print("Screenshot saved to \(outputPath)")
                }
            } catch let error as VphoneError {
                Output.printError(code: error.code, message: error.description,
                                hint: error.hint, useJson: globals.useJson)
                throw ExitCode(2)
            }
            return
        }

        if session.isDeviceMode, let udid = session.deviceUDID {
            let bridge = DeviceBridge(udid: udid)
            do {
                try bridge.screenshot(path: outputPath)
                if globals.useJson {
                    print(Output.json(ScreenshotResult(path: outputPath, success: true, mode: "device")))
                } else {
                    print("Screenshot saved to \(outputPath)")
                }
            } catch {
                let wda = DeviceWDA(udid: udid)
                do {
                    try wda.screenshot(path: outputPath)
                    if globals.useJson {
                        print(Output.json(ScreenshotResult(path: outputPath, success: true, mode: "device-wda")))
                    } else {
                        print("Screenshot saved to \(outputPath) (via WDA)")
                    }
                } catch let wdaErr as WDAError {
                    Output.printError(code: wdaErr.code, message: wdaErr.description,
                                    hint: wdaErr.hint, useJson: globals.useJson)
                    throw ExitCode(2)
                }
            }
            return
        }

        if session.isMirrorMode {
            let mirror = MirrorBridge()
            do {
                try mirror.screenshot(to: outputPath)
                if globals.useJson {
                    print(Output.json(ScreenshotResult(path: outputPath, success: true, mode: "mirror")))
                } else {
                    print("Screenshot saved to \(outputPath)")
                }
            } catch let error as MirrorError {
                Output.printError(code: error.code, message: error.description,
                                hint: error.hint, useJson: globals.useJson)
                throw ExitCode(2)
            }
            return
        }

        if session.isSimulatorMode, let udid = session.simulatorUDID {
            let bridge = SimulatorBridge(udid: udid)
            do {
                // Use recording-safe screenshot when recording is active to avoid killing simctl recordVideo
                if session.recording != nil {
                    try bridge.screenshotDuringRecording(to: outputPath)
                } else {
                    try bridge.screenshot(to: outputPath)
                }
                if globals.useJson {
                    print(Output.json(ScreenshotResult(path: outputPath, success: true, mode: "simulator")))
                } else {
                    print("Screenshot saved to \(outputPath)")
                }
            } catch let error as SimulatorError {
                Output.printError(code: error.code, message: error.description,
                                hint: error.hint, useJson: globals.useJson)
                throw ExitCode(2)
            }
            return
        }

        guard let pid = session.pid else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        guard AXClient.isProcessRunning(pid: pid) else {
            Output.printError(code: "APP_NOT_RUNNING", message: "Target app (PID \(pid)) is no longer running",
                            hint: "Reconnect with: agent-swift connect", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let success = AXClient.captureScreenshot(pid: pid, path: outputPath)

        if success {
            if globals.useJson {
                print(Output.json(ScreenshotResult(path: outputPath, success: true, mode: "desktop")))
            } else {
                print("Screenshot saved to \(outputPath)")
            }
        } else {
            Output.printError(code: "SCREENSHOT_FAILED", message: "Failed to capture screenshot",
                            hint: "Ensure the app window is visible on screen", useJson: globals.useJson)
            throw ExitCode(2)
        }
    }
}

// MARK: - Is

struct IsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "is", abstract: "Assert element condition")

    @OptionGroup var globals: GlobalOptions

    @Argument(help: "Condition: exists, visible, enabled, or focused")
    var condition: String

    @Argument(help: "Element ref (e.g. @e1)")
    var ref: String

    struct IsResult: Codable {
        let ref: String
        let condition: String
        let result: Bool
    }

    func run() throws {
        let store = SessionStore()
        let session = store.load()

        guard ["exists", "visible", "enabled", "focused"].contains(condition) else {
            Output.printError(code: "INVALID_ARGS", message: "Unknown condition: \(condition)",
                            hint: "Use: exists, visible, enabled, or focused", useJson: globals.useJson)
            throw ExitCode(2)
        }

        guard session.isConnected, let pid = session.pid else {
            // No session: element can't exist/be visible/enabled/focused → assertion false
            if globals.useJson {
                print(Output.json(IsResult(ref: ref, condition: condition, result: false)))
            } else {
                print("false")
            }
            throw ExitCode(1)
        }

        let refKey = ref.hasPrefix("@") ? String(ref.dropFirst()) : ref

        // For "exists", we check if the ref resolves at all
        let root = AXClient.appElement(pid: pid)
        let tree = AXClient.walkTree(element: root)
        let allNodes = AXClient.flattenTree(tree)
        let useInteractive = session.interactiveSnapshot ?? false
        let nodes = useInteractive ? allNodes.filter { $0.isInteractive } : allNodes

        guard let numIndex = Int(String(refKey.dropFirst())) else {
            Output.printError(code: "INVALID_INPUT", message: "Invalid ref format: \(ref)",
                            hint: "Use @eN format (e.g. @e1)", useJson: globals.useJson)
            throw ExitCode(2)
        }
        let index = numIndex - 1

        let elementExists = index >= 0 && index < nodes.count
        let result: Bool

        switch condition {
        case "exists":
            result = elementExists
        case "visible":
            result = elementExists && nodes[index].position != nil && nodes[index].size != nil
        case "enabled":
            result = elementExists && nodes[index].enabled
        case "focused":
            result = elementExists && nodes[index].focused
        default:
            result = false
        }

        if globals.useJson {
            print(Output.json(IsResult(ref: ref, condition: condition, result: result)))
        } else {
            print(result ? "true" : "false")
        }

        // Exit 0 for true, exit 1 for false (NOT exit 2 — 1 means assertion false)
        if !result {
            throw ExitCode(1)
        }
    }
}

// MARK: - Wait

struct WaitCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "wait", abstract: "Wait for condition or delay")

    @OptionGroup var globals: GlobalOptions

    @Argument(help: "Condition (exists, visible, text, gone) or delay in ms")
    var condition: String

    @Argument(help: "Target: ref (@e1) or text to match")
    var target: String?

    @Option(name: .long, help: "Timeout in ms (default: 5000, or AGENT_SWIFT_TIMEOUT)")
    var timeout: Int?

    @Option(name: .long, help: "Poll interval in ms (default: 250)")
    var interval: Int = 250

    /// Resolved timeout: --timeout flag > AGENT_SWIFT_TIMEOUT env > 5000ms default
    var resolvedTimeout: Int {
        if let t = timeout { return t }
        if let envStr = ProcessInfo.processInfo.environment["AGENT_SWIFT_TIMEOUT"],
           let envVal = Int(envStr) { return envVal }
        return 5000
    }

    struct WaitResult: Codable {
        let condition: String
        let target: String?
        let success: Bool
        let elapsed: Int
    }

    func run() throws {
        let store = SessionStore()
        let session = store.load()

        // Simple delay: wait <ms>
        if let delayMs = Int(condition) {
            Thread.sleep(forTimeInterval: Double(delayMs) / 1000.0)
            if globals.useJson {
                print(Output.json(WaitResult(condition: "delay", target: "\(delayMs)ms", success: true, elapsed: delayMs)))
            } else {
                print("Waited \(delayMs)ms")
            }
            return
        }

        guard session.isConnected, let pid = session.pid else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        guard ["exists", "visible", "text", "gone"].contains(condition) else {
            Output.printError(code: "INVALID_ARGS", message: "Unknown condition: \(condition)",
                            hint: "Use: exists, visible, text, gone, or a delay in ms", useJson: globals.useJson)
            throw ExitCode(2)
        }

        guard let target = target else {
            Output.printError(code: "INVALID_ARGS", message: "Missing target for condition '\(condition)'",
                            hint: "Example: agent-swift wait exists @e1", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let useInteractive = session.interactiveSnapshot ?? false
        let startTime = Date()
        let timeoutSec = Double(resolvedTimeout) / 1000.0
        let intervalSec = Double(interval) / 1000.0

        while true {
            let elapsed = Date().timeIntervalSince(startTime)
            if elapsed >= timeoutSec {
                Output.printError(code: "TIMEOUT", message: "Timed out waiting for \(condition) \(target) after \(resolvedTimeout)ms",
                                hint: "Increase --timeout or verify target state", useJson: globals.useJson)
                throw ExitCode(2)
            }

            let root = AXClient.appElement(pid: pid)
            let tree = AXClient.walkTree(element: root)
            let allNodes = AXClient.flattenTree(tree)
            let nodes = useInteractive ? allNodes.filter { $0.isInteractive } : allNodes

            var conditionMet = false

            switch condition {
            case "exists":
                let refKey = target.hasPrefix("@") ? String(target.dropFirst()) : target
                if let numIndex = Int(String(refKey.dropFirst())) {
                    conditionMet = (numIndex - 1) >= 0 && (numIndex - 1) < nodes.count
                }
            case "visible":
                let refKey = target.hasPrefix("@") ? String(target.dropFirst()) : target
                if let numIndex = Int(String(refKey.dropFirst())) {
                    let idx = numIndex - 1
                    if idx >= 0 && idx < nodes.count {
                        conditionMet = nodes[idx].position != nil && nodes[idx].size != nil
                    }
                }
            case "text":
                conditionMet = nodes.contains { node in
                    node.displayLabel?.contains(target) == true
                }
            case "gone":
                let refKey = target.hasPrefix("@") ? String(target.dropFirst()) : target
                if let numIndex = Int(String(refKey.dropFirst())) {
                    conditionMet = (numIndex - 1) < 0 || (numIndex - 1) >= nodes.count
                }
            default:
                break
            }

            if conditionMet {
                let elapsedMs = Int(Date().timeIntervalSince(startTime) * 1000)
                if globals.useJson {
                    print(Output.json(WaitResult(condition: condition, target: target, success: true, elapsed: elapsedMs)))
                } else {
                    print("Condition met: \(condition) \(target) (\(elapsedMs)ms)")
                }
                return
            }

            Thread.sleep(forTimeInterval: intervalSec)
        }
    }
}

// MARK: - Scroll

struct ScrollCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "scroll", abstract: "Scroll by direction or element ref")

    @OptionGroup var globals: GlobalOptions

    @Argument(help: "Target: @ref, up, or down")
    var target: String

    @Option(name: .long, help: "Scroll amount in lines (default: 5)")
    var amount: Int = 5

    @Flag(name: .long, help: "Use background PID delivery (no focus steal, no cursor move)")
    var background = false

    struct ScrollResult: Codable {
        let target: String
        let success: Bool
        var delivery: String? = nil
    }

    func run() throws {
        let store = SessionStore()
        let session = store.load()

        guard session.isConnected else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Dry-run: validate target, report what would happen, skip action
        if globals.dryRun {
            struct DryRunResult: Codable {
                let command: String
                let target: String
                let amount: Int
                let dryRun: Bool
            }
            let result = DryRunResult(command: "scroll", target: target, amount: amount, dryRun: true)
            if globals.useJson {
                print(Output.json(result))
            } else {
                print("[dry-run] Would scroll \(target)")
            }
            return
        }

        if session.isMirrorMode {
            try scrollMirror()
            return
        }

        if session.isSimulatorMode, let udid = session.simulatorUDID {
            try scrollSimulator(udid: udid)
            return
        }

        guard let pid = session.pid else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        guard AXClient.isProcessRunning(pid: pid) else {
            Output.printError(code: "APP_NOT_RUNNING", message: "Target app (PID \(pid)) is no longer running",
                            hint: "Reconnect with: agent-swift connect", useJson: globals.useJson)
            throw ExitCode(2)
        }

        switch target {
        case "up", "down":
            let scrollAmount = target == "up" ? Int32(amount) : -Int32(amount)
            let useBackground = background || session.isMirrorMode || ProcessInfo.processInfo.environment["AGENT_SWIFT_BACKGROUND"] == "1"

            if useBackground, let wid = session.windowID, SkyLightBridge.shared.canPostToPid {
                // Background scroll: PID-targeted via SkyLight
                // Use actual window center as scroll position
                let scrollPoint: CGPoint
                if let windowList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]],
                   let win = windowList.first(where: { ($0[kCGWindowNumber as String] as? Int) == wid }),
                   let bounds = win[kCGWindowBounds as String] as? [String: Any],
                   let wx = bounds["X"] as? Double, let wy = bounds["Y"] as? Double,
                   let ww = bounds["Width"] as? Double, let wh = bounds["Height"] as? Double {
                    scrollPoint = CGPoint(x: wx + ww / 2, y: wy + wh / 2)
                } else {
                    scrollPoint = CGPoint(x: 400, y: 300)
                }
                let focusGuard = FocusGuard()
                let success = focusGuard.withSuppression(for: pid) {
                    EventStamping.backgroundScroll(at: scrollPoint, pid: pid, windowID: CGWindowID(wid), deltaY: scrollAmount)
                }
                if success {
                    if globals.useJson {
                        print(Output.json(ScrollResult(target: target, success: true, delivery: "background")))
                    } else {
                        print("Scrolled \(target) [background]")
                    }
                } else {
                    Output.printError(code: "SCROLL_FAILED", message: "Background scroll failed",
                                    hint: "Try without --background flag", useJson: globals.useJson)
                    throw ExitCode(2)
                }
            } else if useBackground && background {
                // --background explicitly requested but preconditions not met
                let reason = session.windowID == nil ? "No window ID (reconnect to resolve)" : "SkyLight not available"
                Output.printError(code: "BACKGROUND_UNAVAILABLE", message: "Background scroll unavailable: \(reason)",
                                hint: "Run: agent-swift connect --bundle-id <id> (to refresh window ID), or remove --background flag", useJson: globals.useJson)
                throw ExitCode(2)
            } else if let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: scrollAmount, wheel2: 0, wheel3: 0) {
                // Foreground scroll
                if let app = NSRunningApplication(processIdentifier: pid_t(pid)) {
                    app.activate()
                    Thread.sleep(forTimeInterval: 0.1)
                }
                event.post(tap: .cgSessionEventTap)
                if globals.useJson {
                    print(Output.json(ScrollResult(target: target, success: true, delivery: "foreground")))
                } else {
                    print("Scrolled \(target)")
                }
            } else {
                Output.printError(code: "SCROLL_FAILED", message: "Failed to create scroll event",
                                hint: "Ensure Accessibility permission is granted", useJson: globals.useJson)
                throw ExitCode(2)
            }
        default:
            let resolved = try resolveRef(target, session: session, pid: pid, useJson: globals.useJson)
            let acted = AXClient.performPress(element: resolved.element, actionName: "AXScrollToVisible")
            if acted {
                if globals.useJson {
                    print(Output.json(ScrollResult(target: target, success: true, delivery: "ax")))
                } else {
                    print("Scrolled \(target) into view")
                }
            } else {
                Output.printError(code: "SCROLL_FAILED", message: "Cannot scroll \(target) into view",
                                hint: "Try: agent-swift scroll up/down", useJson: globals.useJson)
                throw ExitCode(2)
            }
        }
    }

    private func scrollSimulator(udid: String) throws {
        let bridge = SimulatorBridge(udid: udid)
        switch target {
        case "up", "down", "left", "right":
            let coords = SimulatorBridge.directionToSwipeCoords(direction: target)
            do {
                try bridge.swipe(fromX: coords.fromX, fromY: coords.fromY,
                                toX: coords.toX, toY: coords.toY)
                if globals.useJson {
                    print(Output.json(ScrollResult(target: target, success: true)))
                } else {
                    print("Scrolled \(target)")
                }
            } catch let error as SimulatorError {
                Output.printError(code: error.code, message: error.description,
                                hint: error.hint, useJson: globals.useJson)
                throw ExitCode(2)
            }
        default:
            Output.printError(code: "INVALID_INPUT", message: "Simulator scroll supports: up, down, left, right",
                            hint: "Example: agent-swift scroll down", useJson: globals.useJson)
            throw ExitCode(2)
        }
    }

    private func scrollMirror() throws {
        let mirror = MirrorBridge()
        switch target {
        case "up", "down", "left", "right":
            let coords = MirrorBridge.directionToSwipeCoords(direction: target)
            do {
                try mirror.swipe(fromX: coords.fromX, fromY: coords.fromY,
                                toX: coords.toX, toY: coords.toY)
                if globals.useJson {
                    print(Output.json(ScrollResult(target: target, success: true)))
                } else {
                    print("Scrolled \(target)")
                }
            } catch let error as MirrorError {
                Output.printError(code: error.code, message: error.description,
                                hint: error.hint, useJson: globals.useJson)
                throw ExitCode(2)
            }
        default:
            Output.printError(code: "INVALID_INPUT", message: "Mirror scroll supports: up, down, left, right",
                            hint: "Example: agent-swift scroll down", useJson: globals.useJson)
            throw ExitCode(2)
        }
    }
}

// MARK: - Click

struct ClickCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "click", abstract: "Click element or coordinates via CGEvent")

    @OptionGroup var globals: GlobalOptions

    @Argument(help: "Target: @ref or x-coordinate")
    var target: String

    @Argument(help: "Y-coordinate (when using x y)")
    var y: Double?

    @Flag(name: .long, help: "Use background PID delivery (no focus steal, no cursor move)")
    var background = false

    struct ClickResult: Codable {
        let clicked: String
        let x: Double
        let y: Double
        let success: Bool
        let mode: String?
        var delivery: String? = nil
        let iosPoint: [String: Double]?
        let screenPoint: [String: Double]?
    }

    func run() throws {
        let store = SessionStore()
        let session = store.load()

        guard session.isConnected else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Dry-run: validate target, report what would happen, skip action
        if globals.dryRun {
            struct DryRunResult: Codable {
                let command: String
                let target: String
                let dryRun: Bool
                let targetValid: Bool
                let bounds: SessionData.RefEntry.Bounds?
            }
            if target.hasPrefix("@") || target.hasPrefix("e") {
                let refKey = target.hasPrefix("@") ? String(target.dropFirst()) : target
                guard let refEntry = session.refs[refKey] else {
                    Output.printError(code: "ELEMENT_NOT_FOUND", message: "Element not found: \(target)",
                                    hint: "Re-run: agent-swift snapshot -i", useJson: globals.useJson)
                    throw ExitCode(2)
                }
                let result = DryRunResult(command: "click", target: target, dryRun: true,
                                           targetValid: true, bounds: refEntry.bounds)
                if globals.useJson {
                    print(Output.json(result))
                } else {
                    print("[dry-run] Would click \(target)")
                }
            } else {
                guard let _ = Double(target), let _ = y else {
                    Output.printError(code: "INVALID_INPUT", message: "Invalid click target: \(target)",
                                    hint: "Use @eN for element ref or 'x y' for coordinates", useJson: globals.useJson)
                    throw ExitCode(2)
                }
                let result = DryRunResult(command: "click", target: target, dryRun: true,
                                           targetValid: true, bounds: nil)
                if globals.useJson {
                    print(Output.json(result))
                } else {
                    print("[dry-run] Would click at \(target), \(y!)")
                }
            }
            return
        }

        if session.isVphoneMode {
            try clickVphone(session: session)
            return
        }

        if session.isDeviceMode, let udid = session.deviceUDID {
            try clickDevice(session: session, udid: udid)
            return
        }

        if session.isMirrorMode {
            try clickMirror()
            return
        }

        if session.isSimulatorMode {
            try clickSimulator(session: session)
            return
        }

        guard let pid = session.pid else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        guard AXClient.isProcessRunning(pid: pid) else {
            Output.printError(code: "APP_NOT_RUNNING", message: "Target app (PID \(pid)) is no longer running",
                            hint: "Reconnect with: agent-swift connect", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let clickPoint: CGPoint
        let clickLabel: String

        if target.hasPrefix("@") || target.hasPrefix("e") {
            let resolved = try resolveRef(target, session: session, pid: pid, useJson: globals.useJson)
            guard let pos = resolved.node.position, let sz = resolved.node.size else {
                Output.printError(code: "NO_BOUNDS", message: "Element \(target) has no position/size",
                                hint: "Element may be offscreen. Try: agent-swift scroll \(target)", useJson: globals.useJson)
                throw ExitCode(2)
            }
            clickPoint = CGPoint(x: pos.x + sz.width / 2, y: pos.y + sz.height / 2)
            clickLabel = target.hasPrefix("@") ? target : "@\(target)"
        } else {
            guard let x = Double(target), let yCoord = y else {
                Output.printError(code: "INVALID_INPUT", message: "Invalid click target: \(target)",
                                hint: "Use @eN for element ref or 'x y' for coordinates", useJson: globals.useJson)
                throw ExitCode(2)
            }
            clickPoint = CGPoint(x: x, y: yCoord)
            clickLabel = "\(Int(x)),\(Int(yCoord))"
        }

        let useBackground = background || ProcessInfo.processInfo.environment["AGENT_SWIFT_BACKGROUND"] == "1"

        if useBackground, let wid = session.windowID, SkyLightBridge.shared.canPostToPid {
            // Background delivery: PID-targeted via SkyLight, no cursor move, no focus steal
            let focusGuard = FocusGuard()
            let success = focusGuard.withSuppression(for: pid) {
                EventStamping.backgroundClick(at: clickPoint, pid: pid, windowID: CGWindowID(wid))
            }
            if success {
                if globals.useJson {
                    print(Output.json(ClickResult(clicked: clickLabel, x: clickPoint.x, y: clickPoint.y,
                                                  success: true, mode: "desktop", delivery: "background", iosPoint: nil, screenPoint: nil)))
                } else {
                    print("Clicked \(clickLabel) at (\(Int(clickPoint.x)), \(Int(clickPoint.y))) [background]")
                }
            } else {
                Output.printError(code: "CLICK_FAILED", message: "Background click failed",
                                hint: "Try without --background flag", useJson: globals.useJson)
                throw ExitCode(2)
            }
        } else if useBackground && background {
            // --background explicitly requested but preconditions not met
            let reason = session.windowID == nil ? "No window ID (reconnect to resolve)" : "SkyLight not available"
            Output.printError(code: "BACKGROUND_UNAVAILABLE", message: "Background click unavailable: \(reason)",
                            hint: "Run: agent-swift connect --bundle-id <id> (to refresh window ID), or remove --background flag", useJson: globals.useJson)
            throw ExitCode(2)
        } else {
            // Foreground delivery: activate app, move cursor
            if let app = NSRunningApplication(processIdentifier: pid_t(pid)) {
                app.activate()
                Thread.sleep(forTimeInterval: 0.1)
            }

            if AXClient.performClick(at: clickPoint) {
                if globals.useJson {
                    print(Output.json(ClickResult(clicked: clickLabel, x: clickPoint.x, y: clickPoint.y,
                                                  success: true, mode: "desktop", delivery: "foreground", iosPoint: nil, screenPoint: nil)))
                } else {
                    print("Clicked \(clickLabel) at (\(Int(clickPoint.x)), \(Int(clickPoint.y)))")
                }
            } else {
                Output.printError(code: "CLICK_FAILED", message: "Failed to create click event",
                                hint: "Ensure Accessibility permission is granted", useJson: globals.useJson)
                throw ExitCode(2)
            }
        }
    }

    private func clickSimulator(session: SessionData) throws {
        guard let udid = session.simulatorUDID else {
            Output.printError(code: "NOT_CONNECTED", message: "No simulator UDID in session",
                            hint: "Reconnect: agent-swift connect --sim", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let tapX: Double
        let tapY: Double
        let clickLabel: String

        if target.hasPrefix("@") || target.hasPrefix("e") {
            let refKey = target.hasPrefix("@") ? String(target.dropFirst()) : target
            guard let refEntry = session.refs[refKey] else {
                Output.printError(code: "ELEMENT_NOT_FOUND", message: "Element not found: \(target)",
                                hint: "Re-run: agent-swift snapshot -i", useJson: globals.useJson)
                throw ExitCode(2)
            }
            guard let bounds = refEntry.bounds else {
                Output.printError(code: "NO_BOUNDS", message: "Element \(target) has no position",
                                hint: "Re-run: agent-swift snapshot -i", useJson: globals.useJson)
                throw ExitCode(2)
            }
            tapX = bounds.x + bounds.width / 2
            tapY = bounds.y + bounds.height / 2
            clickLabel = target.hasPrefix("@") ? target : "@\(target)"

            let idb = IdbBridge(udid: udid)
            do {
                try idb.tap(x: tapX, y: tapY)
                if globals.useJson {
                    print(Output.json(ClickResult(
                        clicked: clickLabel, x: tapX, y: tapY, success: true,
                        mode: "simulator",
                        iosPoint: ["x": tapX, "y": tapY],
                        screenPoint: nil
                    )))
                } else {
                    print("Tapped iOS (\(Int(tapX)), \(Int(tapY)))")
                }
                return
            } catch {
                // idb failed — fall through to CGEvent
            }
        } else {
            guard let x = Double(target), let yCoord = y else {
                Output.printError(code: "INVALID_INPUT", message: "Invalid click target: \(target)",
                                hint: "Use @eN for element ref or 'x y' for coordinates", useJson: globals.useJson)
                throw ExitCode(2)
            }
            tapX = x
            tapY = yCoord
            clickLabel = "\(Int(x)),\(Int(yCoord))"
        }

        let bridge = SimulatorBridge(udid: udid)
        do {
            let info = try bridge.windowInfo()
            let screenPoint = SimulatorBridge.iosPointToScreen(CGPoint(x: tapX, y: tapY), windowInfo: info)
            try bridge.tap(x: tapX, y: tapY)
            if globals.useJson {
                print(Output.json(ClickResult(
                    clicked: clickLabel, x: tapX, y: tapY, success: true,
                    mode: "simulator",
                    iosPoint: ["x": tapX, "y": tapY],
                    screenPoint: ["x": screenPoint.x, "y": screenPoint.y]
                )))
            } else {
                print("Tapped iOS (\(Int(tapX)), \(Int(tapY))) → screen (\(Int(screenPoint.x)), \(Int(screenPoint.y)))")
            }
        } catch let error as SimulatorError {
            Output.printError(code: error.code, message: error.description,
                            hint: error.hint, useJson: globals.useJson)
            throw ExitCode(2)
        }
    }

    private func clickVphone(session: SessionData) throws {
        let tapX: Double
        let tapY: Double
        let clickLabel: String

        if target.hasPrefix("@") || target.hasPrefix("e") {
            let refKey = target.hasPrefix("@") ? String(target.dropFirst()) : target
            guard let refEntry = session.refs[refKey] else {
                Output.printError(code: "ELEMENT_NOT_FOUND", message: "Element not found: \(target)",
                                hint: "Re-run: agent-swift snapshot -i", useJson: globals.useJson)
                throw ExitCode(2)
            }
            guard let bounds = refEntry.bounds else {
                Output.printError(code: "NO_BOUNDS", message: "Element \(target) has no position",
                                hint: "Re-run: agent-swift snapshot -i", useJson: globals.useJson)
                throw ExitCode(2)
            }
            tapX = bounds.x + bounds.width / 2
            tapY = bounds.y + bounds.height / 2
            clickLabel = target.hasPrefix("@") ? target : "@\(target)"
        } else {
            guard let x = Double(target), let yCoord = y else {
                Output.printError(code: "INVALID_INPUT", message: "Invalid click target: \(target)",
                                hint: "Use @eN for element ref or 'x y' for coordinates", useJson: globals.useJson)
                throw ExitCode(2)
            }
            tapX = x
            tapY = yCoord
            clickLabel = "\(Int(x)),\(Int(yCoord))"
        }

        let bridge = VphoneBridge(vmName: session.vphoneVM ?? "unknown", socketPath: session.vphoneSocket, vmIP: session.vphoneIP)
        do {
            try bridge.tap(x: tapX, y: tapY)
            if globals.useJson {
                print(Output.json(ClickResult(
                    clicked: clickLabel, x: tapX, y: tapY, success: true,
                    mode: "vphone",
                    iosPoint: ["x": tapX, "y": tapY],
                    screenPoint: nil
                )))
            } else {
                print("Tapped vphone (\(Int(tapX)), \(Int(tapY)))")
            }
        } catch let error as VphoneError {
            Output.printError(code: error.code, message: error.description,
                            hint: error.hint, useJson: globals.useJson)
            throw ExitCode(2)
        }
    }

    private func clickDevice(session: SessionData, udid: String) throws {
        let tapX: Double
        let tapY: Double
        let clickLabel: String

        if target.hasPrefix("@") || target.hasPrefix("e") {
            let refKey = target.hasPrefix("@") ? String(target.dropFirst()) : target
            guard let refEntry = session.refs[refKey] else {
                Output.printError(code: "ELEMENT_NOT_FOUND", message: "Element not found: \(target)",
                                hint: "Re-run: agent-swift snapshot -i", useJson: globals.useJson)
                throw ExitCode(2)
            }
            guard let bounds = refEntry.bounds else {
                Output.printError(code: "NO_BOUNDS", message: "Element \(target) has no position",
                                hint: "Re-run: agent-swift snapshot -i", useJson: globals.useJson)
                throw ExitCode(2)
            }
            tapX = bounds.x + bounds.width / 2
            tapY = bounds.y + bounds.height / 2
            clickLabel = target.hasPrefix("@") ? target : "@\(target)"
        } else {
            guard let x = Double(target), let yCoord = y else {
                Output.printError(code: "INVALID_INPUT", message: "Invalid click target: \(target)",
                                hint: "Use @eN for element ref or 'x y' for coordinates", useJson: globals.useJson)
                throw ExitCode(2)
            }
            tapX = x
            tapY = yCoord
            clickLabel = "\(Int(x)),\(Int(yCoord))"
        }

        let wda = DeviceWDA(udid: udid)
        do {
            try wda.tap(x: tapX, y: tapY)
            if globals.useJson {
                print(Output.json(ClickResult(
                    clicked: clickLabel, x: tapX, y: tapY, success: true,
                    mode: "device",
                    iosPoint: ["x": tapX, "y": tapY],
                    screenPoint: nil
                )))
            } else {
                print("Tapped device (\(Int(tapX)), \(Int(tapY)))")
            }
        } catch let error as WDAError {
            Output.printError(code: error.code, message: error.description,
                            hint: error.hint, useJson: globals.useJson)
            throw ExitCode(2)
        }
    }

    private func clickMirror() throws {
        guard let tapX = Double(target), let tapY = y else {
            Output.printError(code: "INVALID_INPUT", message: "Mirror mode requires x y coordinates",
                            hint: "Example: agent-swift click 200 400", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let mirror = MirrorBridge()
        do {
            let info = try mirror.windowInfo()
            let screenPoint = MirrorBridge.iosPointToScreen(CGPoint(x: tapX, y: tapY), windowInfo: info)
            try mirror.tap(x: tapX, y: tapY)
            let clickLabel = "\(Int(tapX)),\(Int(tapY))"
            if globals.useJson {
                print(Output.json(ClickResult(
                    clicked: clickLabel, x: tapX, y: tapY, success: true,
                    mode: "mirror",
                    delivery: "background",
                    iosPoint: ["x": tapX, "y": tapY],
                    screenPoint: ["x": screenPoint.x, "y": screenPoint.y]
                )))
            } else {
                print("Tapped iOS (\(Int(tapX)), \(Int(tapY))) → screen (\(Int(screenPoint.x)), \(Int(screenPoint.y))) [background]")
            }
        } catch let error as MirrorError {
            Output.printError(code: error.code, message: error.description,
                            hint: error.hint, useJson: globals.useJson)
            throw ExitCode(2)
        }
    }
}

// MARK: - Type

struct TypeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "type", abstract: "Type text into focused field")

    @OptionGroup var globals: GlobalOptions

    @Argument(help: "Text to type")
    var text: String

    @Flag(name: .long, help: "Use background PID delivery (no focus steal)")
    var background = false

    struct TypeResult: Codable {
        let typed: String
        let success: Bool
        var method: String? = nil
        var delivery: String? = nil
    }

    func run() throws {
        let store = SessionStore()
        let session = store.load()

        guard session.isConnected else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Dry-run: validate session, report what would happen, skip action
        if globals.dryRun {
            struct DryRunResult: Codable {
                let command: String
                let text: String
                let dryRun: Bool
            }
            let result = DryRunResult(command: "type", text: text, dryRun: true)
            if globals.useJson {
                print(Output.json(result))
            } else {
                print("[dry-run] Would type \"\(text)\"")
            }
            return
        }

        if session.isDeviceMode, let udid = session.deviceUDID {
            let wda = DeviceWDA(udid: udid)
            do {
                try wda.typeText(text)
                let result = TypeResult(typed: text, success: true, method: "wda")
                if globals.useJson { print(Output.json(result)) }
                else { print("Typed \"\(text)\" (WDA)") }
            } catch let error as WDAError {
                Output.printError(code: error.code, message: error.description,
                                hint: error.hint, useJson: globals.useJson)
                throw ExitCode(2)
            }
            return
        }

        if session.isSimulatorMode, let udid = session.simulatorUDID {
            try typeSimulator(udid: udid)
            return
        }

        if session.isMirrorMode {
            try typeMirror()
            return
        }

        guard let pid = session.pid else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // macOS AX mode: find focused element and fill it
        guard AXClient.isProcessRunning(pid: pid) else {
            Output.printError(code: "APP_NOT_RUNNING", message: "Target app (PID \(pid)) is no longer running",
                            hint: "Reconnect with: agent-swift connect", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let useBackground = background || ProcessInfo.processInfo.environment["AGENT_SWIFT_BACKGROUND"] == "1"

        if useBackground && !SkyLightBridge.shared.canPostToPid && background {
            // --background explicitly requested but SkyLight not available
            Output.printError(code: "BACKGROUND_UNAVAILABLE", message: "Background type unavailable: SkyLight not available",
                            hint: "Remove --background flag to use foreground mode", useJson: globals.useJson)
            throw ExitCode(2)
        }

        if useBackground && SkyLightBridge.shared.canPostToPid {
            // Background delivery: AX semantic (preferred) + SkyLight keyboard (fallback)
            let root = AXClient.appElement(pid: pid)
            let focusedEl = AXClient.focusedElement(of: root)
            let focusGuard = FocusGuard()
            let (success, method) = focusGuard.withSuppression(for: pid) {
                EventStamping.backgroundType(text: text, pid: pid, focusElement: focusedEl)
            }
            if success {
                if globals.useJson {
                    print(Output.json(TypeResult(typed: text, success: true, method: method, delivery: "background")))
                } else {
                    print("Typed \"\(text)\" [background/\(method)]")
                }
            } else {
                Output.printError(code: "TYPE_FAILED", message: "Background type failed",
                                hint: "Try without --background flag", useJson: globals.useJson)
                throw ExitCode(2)
            }
        } else {
            // Foreground path: AX fill or CGEvent fallback
            let root = AXClient.appElement(pid: pid)
            let focusedElement = AXClient.focusedElement(of: root)
            if let focused = focusedElement {
                if AXClient.performFill(element: focused, text: text) {
                    if globals.useJson {
                        print(Output.json(TypeResult(typed: text, success: true, delivery: "foreground")))
                    } else {
                        print("Typed \"\(text)\"")
                    }
                    return
                }
            }

            // If connected to Simulator in desktop mode, use pasteboard
            // (CGEvent virtualKey: 0 maps to 'a' in Simulator)
            if session.bundleId == "com.apple.iphonesimulator" {
                // Quick detection: find booted UDID with short timeout
                let (listOut, listExit) = SimulatorBridge.runSimctl(
                    ["list", "devices", "booted", "-j"], timeout: 5)
                if listExit == 0,
                   let data = listOut.data(using: .utf8),
                   let devices = try? SimulatorBridge.parseDeviceList(data),
                   let booted = devices.first(where: { $0.isBooted }) {
                    let bridge = SimulatorBridge(udid: booted.udid)
                    do {
                        try bridge.typeViaPasteboard(text: text)
                        if globals.useJson {
                            print(Output.json(TypeResult(typed: text, success: true, method: "pasteboard", delivery: "foreground")))
                        } else {
                            print("Typed \"\(text)\" (via pasteboard)")
                        }
                        return
                    } catch {
                        // Fall through to CGEvent
                    }
                }
                // If detection failed/timed out, warn — CGEvent will type 'a'
            }

            // Fallback: use CGEvent key-by-key typing (works for regular macOS apps)
            if let app = NSRunningApplication(processIdentifier: pid_t(pid)) {
                app.activate()
                Thread.sleep(forTimeInterval: 0.1)
            }
            typeViaCGEvent(text: text)
            if globals.useJson {
                print(Output.json(TypeResult(typed: text, success: true, delivery: "foreground")))
            } else {
                print("Typed \"\(text)\" (via keystroke)")
            }
        }
    }

    private func typeSimulator(udid: String) throws {
        let store = SessionStore()
        let session = store.load()

        // If idb was already known broken (snapshot used AX fallback), skip idb text
        let idbBroken = session.snapshotMethod == "ax"

        if !idbBroken {
            // Try idb first — but verify it actually works by probing
            let simAX = SimAXBridge(udid: udid)
            let (idbOk, _) = simAX.probeIdb()
            if idbOk {
                let idb = IdbBridge(udid: udid)
                do {
                    try idb.text(input: text)
                    if globals.useJson {
                        print(Output.json(TypeResult(typed: text, success: true, method: "idb")))
                    } else {
                        print("Typed \"\(text)\"")
                    }
                    return
                } catch {
                    // Fall through to CGEvent
                }
            }
        }

        // Use pasteboard-based typing (pbcopy + Cmd+V) — CGEvent key codes
        // don't work for Simulator because it reads virtualKey not unicode string
        let bridge = SimulatorBridge(udid: udid)
        do {
            try bridge.typeViaPasteboard(text: text)
            if globals.useJson {
                print(Output.json(TypeResult(typed: text, success: true, method: "pasteboard")))
            } else {
                print("Typed \"\(text)\" (via pasteboard)")
            }
        } catch let pbError {
            Output.printError(code: "SIM_TYPE_FAILED",
                            message: "Type failed: \(pbError)",
                            hint: "Ensure Simulator.app is running and focused",
                            useJson: globals.useJson)
            throw ExitCode(2)
        }
    }

    private func typeMirror() throws {
        typeViaCGEvent(text: text)
        if globals.useJson {
            print(Output.json(TypeResult(typed: text, success: true)))
        } else {
            print("Typed \"\(text)\" (via keystroke)")
        }
    }

    private func typeViaCGEvent(text: String) {
        #if canImport(AppKit)
        for char in text {
            let str = String(char)
            let src = CGEventSource(stateID: .hidSystemState)
            if let keyDown = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
               let keyUp = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                let nsStr = str as NSString
                var unichar = nsStr.character(at: 0)
                keyDown.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unichar)
                keyUp.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unichar)
                keyDown.post(tap: .cgSessionEventTap)
                Thread.sleep(forTimeInterval: 0.02)
                keyUp.post(tap: .cgSessionEventTap)
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        #endif
    }
}

// MARK: - Swipe

struct SwipeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "swipe", abstract: "Swipe gesture by coordinates")

    @OptionGroup var globals: GlobalOptions

    @Argument(help: "Start X coordinate")
    var fromX: Double

    @Argument(help: "Start Y coordinate")
    var fromY: Double

    @Argument(help: "End X coordinate")
    var toX: Double

    @Argument(help: "End Y coordinate")
    var toY: Double

    @Option(name: .long, help: "Swipe duration in seconds (default: 0.3)")
    var duration: Double = 0.3

    struct SwipeResult: Codable {
        let from: [String: Double]
        let to: [String: Double]
        let success: Bool
    }

    func run() throws {
        let store = SessionStore()
        let session = store.load()

        guard session.isConnected else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Dry-run: validate coordinates, report what would happen, skip action
        if globals.dryRun {
            struct DryRunResult: Codable {
                let command: String
                let from: [String: Double]
                let to: [String: Double]
                let dryRun: Bool
            }
            let result = DryRunResult(command: "swipe",
                                       from: ["x": fromX, "y": fromY],
                                       to: ["x": toX, "y": toY],
                                       dryRun: true)
            if globals.useJson {
                print(Output.json(result))
            } else {
                print("[dry-run] Would swipe from (\(Int(fromX)), \(Int(fromY))) to (\(Int(toX)), \(Int(toY)))")
            }
            return
        }

        if session.isVphoneMode {
            try swipeVphone(session: session)
            return
        }

        if session.isDeviceMode, let udid = session.deviceUDID {
            let wda = DeviceWDA(udid: udid)
            do {
                try wda.swipe(fromX: fromX, fromY: fromY, toX: toX, toY: toY, duration: duration)
                let result = SwipeResult(from: ["x": fromX, "y": fromY], to: ["x": toX, "y": toY], success: true)
                if globals.useJson { print(Output.json(result)) }
                else { print("Swiped from (\(Int(fromX)),\(Int(fromY))) to (\(Int(toX)),\(Int(toY))) (WDA)") }
            } catch let error as WDAError {
                Output.printError(code: error.code, message: error.description,
                                hint: error.hint, useJson: globals.useJson)
                throw ExitCode(2)
            }
            return
        }

        if session.isSimulatorMode, let udid = session.simulatorUDID {
            try swipeSimulator(udid: udid)
            return
        }

        if session.isMirrorMode {
            try swipeMirror()
            return
        }

        guard let pid = session.pid else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // macOS desktop mode: CGEvent drag
        if let app = NSRunningApplication(processIdentifier: pid_t(pid)) {
            app.activate()
            Thread.sleep(forTimeInterval: 0.1)
        }
        swipeViaCGEvent(from: CGPoint(x: fromX, y: fromY), to: CGPoint(x: toX, y: toY), duration: duration)

        let result = SwipeResult(from: ["x": fromX, "y": fromY], to: ["x": toX, "y": toY], success: true)
        if globals.useJson {
            print(Output.json(result))
        } else {
            print("Swiped from (\(Int(fromX)), \(Int(fromY))) to (\(Int(toX)), \(Int(toY)))")
        }
    }

    private func swipeSimulator(udid: String) throws {
        let bridge = SimulatorBridge(udid: udid)
        do {
            try bridge.swipe(fromX: fromX, fromY: fromY, toX: toX, toY: toY, duration: duration)
            let result = SwipeResult(from: ["x": fromX, "y": fromY], to: ["x": toX, "y": toY], success: true)
            if globals.useJson {
                print(Output.json(result))
            } else {
                print("Swiped from (\(Int(fromX)), \(Int(fromY))) to (\(Int(toX)), \(Int(toY)))")
            }
        } catch let error as SimulatorError {
            Output.printError(code: error.code, message: error.description,
                            hint: error.hint, useJson: globals.useJson)
            throw ExitCode(2)
        }
    }

    private func swipeVphone(session: SessionData) throws {
        let bridge = VphoneBridge(vmName: session.vphoneVM ?? "unknown", socketPath: session.vphoneSocket, vmIP: session.vphoneIP)
        do {
            try bridge.swipe(fromX: fromX, fromY: fromY, toX: toX, toY: toY, durationMs: Int(duration * 1000))
            let result = SwipeResult(from: ["x": fromX, "y": fromY], to: ["x": toX, "y": toY], success: true)
            if globals.useJson {
                print(Output.json(result))
            } else {
                print("Swiped from (\(Int(fromX)), \(Int(fromY))) to (\(Int(toX)), \(Int(toY)))")
            }
        } catch let error as VphoneError {
            Output.printError(code: error.code, message: error.description,
                            hint: error.hint, useJson: globals.useJson)
            throw ExitCode(2)
        }
    }

    private func swipeMirror() throws {
        let mirror = MirrorBridge()
        do {
            try mirror.swipe(fromX: fromX, fromY: fromY, toX: toX, toY: toY, duration: duration)
            let result = SwipeResult(from: ["x": fromX, "y": fromY], to: ["x": toX, "y": toY], success: true)
            if globals.useJson {
                print(Output.json(result))
            } else {
                print("Swiped from (\(Int(fromX)), \(Int(fromY))) to (\(Int(toX)), \(Int(toY)))")
            }
        } catch let error as MirrorError {
            Output.printError(code: error.code, message: error.description,
                            hint: error.hint, useJson: globals.useJson)
            throw ExitCode(2)
        }
    }

    private func swipeViaCGEvent(from: CGPoint, to: CGPoint, duration: Double) {
        #if canImport(AppKit)
        let steps = max(Int(duration * 60), 5) // ~60fps
        guard let mouseDown = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                       mouseCursorPosition: from, mouseButton: .left) else { return }
        mouseDown.post(tap: .cgSessionEventTap)
        Thread.sleep(forTimeInterval: 0.02)

        for i in 1...steps {
            let progress = Double(i) / Double(steps)
            let x = from.x + (to.x - from.x) * progress
            let y = from.y + (to.y - from.y) * progress
            if let drag = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged,
                                   mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: .left) {
                drag.post(tap: .cgSessionEventTap)
            }
            Thread.sleep(forTimeInterval: duration / Double(steps))
        }

        if let mouseUp = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                                  mouseCursorPosition: to, mouseButton: .left) {
            mouseUp.post(tap: .cgSessionEventTap)
        }
        #endif
    }
}

// MARK: - Record

struct RecordCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "record",
        abstract: "Screen video recording",
        discussion: """
            Record screen video and extract frames at any timestamp.

            Workflow:
              1. record start       → begin recording
              2. record frame --at 0  → live screenshot (current screen only)
              3. record stop        → finalize video
              4. record frame --at 4  → extract frame at 4th second from video

            NOTE: Frame lookback (--at a past timestamp) is only available AFTER
            record stop. During recording, record frame returns a live screenshot
            of the current screen regardless of --at value. Plan your workflow:
            record first, then extract any frame you need from the finished video.
            """,
        subcommands: [
            RecordStartCommand.self,
            RecordStopCommand.self,
            RecordFrameCommand.self,
            RecordFramesCommand.self,
            RecordStatusCommand.self
        ]
    )
}

struct RecordStartCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "start", abstract: "Start screen recording")

    @OptionGroup var globals: GlobalOptions

    @Option(name: .long, help: "Output video file path (default: ~/.agent-swift/recording-<sessionId>.mp4)")
    var output: String?

    struct StartResult: Codable {
        let sessionId: String
        let videoPath: String
        let startTime: String
        let mode: String
    }

    func run() throws {
        let store = SessionStore()
        var session = store.load()

        guard session.isConnected else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect first", useJson: globals.useJson)
            throw ExitCode(2)
        }

        if session.recording != nil {
            Output.printError(code: "RECORDING_ACTIVE", message: "A recording is already in progress",
                            hint: "Stop it first: agent-swift record stop", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let sessionId = String(UUID().uuidString.prefix(8)).lowercased()
        let now = ISO8601DateFormatter().string(from: Date())

        let videoPath: String
        if let customPath = output {
            // Ensure parent directory exists
            let parentDir = (customPath as NSString).deletingLastPathComponent
            if !parentDir.isEmpty {
                try FileManager.default.createDirectory(atPath: parentDir, withIntermediateDirectories: true)
            }
            videoPath = customPath
        } else {
            let sessionDir: String
            if let home = ProcessInfo.processInfo.environment["AGENT_SWIFT_HOME"] {
                sessionDir = home
            } else {
                sessionDir = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".agent-swift").path
            }
            try FileManager.default.createDirectory(atPath: sessionDir, withIntermediateDirectories: true)
            videoPath = "\(sessionDir)/recording-\(sessionId).mp4"
        }

        let mode: String
        let recordProcess = Process()

        if session.isSimulatorMode, let udid = session.simulatorUDID {
            mode = "simulator"
            // xcrun simctl io <udid> recordVideo --codec h264 --force <path>
            recordProcess.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            recordProcess.arguments = ["simctl", "io", udid, "recordVideo", "--codec", "h264", "--force", videoPath]
        } else if session.isMirrorMode {
            mode = "mirror"
            // screencapture -v <path> — records screen video
            recordProcess.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            recordProcess.arguments = ["-v", videoPath]
        } else {
            mode = "desktop"
            recordProcess.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            recordProcess.arguments = ["-v", videoPath]
        }

        recordProcess.standardOutput = FileHandle.nullDevice
        recordProcess.standardError = FileHandle.nullDevice

        do {
            try recordProcess.run()
        } catch {
            Output.printError(code: "RECORD_START_FAILED", message: "Failed to start recording: \(error.localizedDescription)",
                            hint: nil, useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Small delay to let the recording process initialize
        Thread.sleep(forTimeInterval: 0.5)

        guard recordProcess.isRunning else {
            Output.printError(code: "RECORD_START_FAILED", message: "Recording process exited immediately",
                            hint: "Check if simctl/screencapture is available", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let recordingSession = RecordingSession(
            sessionId: sessionId,
            pid: recordProcess.processIdentifier,
            videoPath: videoPath,
            startTime: now,
            mode: mode
        )
        session.recording = recordingSession
        try store.save(session)

        let result = StartResult(sessionId: sessionId, videoPath: videoPath, startTime: now, mode: mode)
        if globals.useJson {
            print(Output.json(result))
        } else {
            print("Recording started (session: \(sessionId), mode: \(mode))")
            print("Video: \(videoPath)")
        }
    }
}

struct RecordStopCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "stop", abstract: "Stop screen recording")

    @OptionGroup var globals: GlobalOptions

    struct StopResult: Codable {
        let sessionId: String
        let videoPath: String
        let duration: Double?
        let fileSize: Int64?
    }

    func run() throws {
        let store = SessionStore()
        var session = store.load()

        guard let recording = session.recording else {
            Output.printError(code: "NO_RECORDING", message: "No active recording",
                            hint: "Start one first: agent-swift record start", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Send SIGINT to the recording process
        let pid = recording.pid
        kill(pid, SIGINT)

        // Wait for the process to finish (up to 5 seconds)
        var waited = 0.0
        while waited < 5.0 {
            if kill(pid, 0) != 0 { break } // process is gone
            Thread.sleep(forTimeInterval: 0.2)
            waited += 0.2
        }

        // If still running after 5s, force kill
        if kill(pid, 0) == 0 {
            kill(pid, SIGKILL)
            Thread.sleep(forTimeInterval: 0.5)
        }

        let sessionId = recording.sessionId
        let videoPath = recording.videoPath

        // Clear recording but preserve video path for frame extraction
        session.lastVideoPath = recording.videoPath
        session.recording = nil
        try store.save(session)

        // Get video metadata
        var duration: Double? = nil
        var fileSize: Int64? = nil

        let fm = FileManager.default
        if fm.fileExists(atPath: videoPath) {
            if let attrs = try? fm.attributesOfItem(atPath: videoPath) {
                fileSize = attrs[.size] as? Int64
            }

            // Try ffprobe for duration
            duration = Self.getVideoDuration(path: videoPath)
        }

        let result = StopResult(sessionId: sessionId, videoPath: videoPath, duration: duration, fileSize: fileSize)
        if globals.useJson {
            print(Output.json(result))
        } else {
            print("Recording stopped (session: \(sessionId))")
            print("Video: \(videoPath)")
            if let d = duration {
                print("Duration: \(String(format: "%.1f", d))s")
            }
            if let s = fileSize {
                let kb = s / 1024
                print("Size: \(kb)KB")
            }
        }
    }

    static func getVideoDuration(path: String) -> Double? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ffprobe", "-v", "quiet", "-print_format", "json", "-show_format", path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let format = json["format"] as? [String: Any],
               let durationStr = format["duration"] as? String,
               let d = Double(durationStr) {
                return d
            }
        } catch {}
        return nil
    }
}

struct RecordFrameCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "frame",
        abstract: "Extract frame from recording at timestamp",
        discussion: """
            During recording: returns a live screenshot (current screen).
            After record stop: extracts the exact frame at --at timestamp from the finalized video.
            Lookback to a past timestamp requires stopping the recording first.

            Video resolution order:
              1. --video flag (explicit path — always wins)
              2. Active recording's video path
              3. Last stopped recording's video path (from session)
              4. Error — no guessing

            Processing flags (applied after extraction):
              --max-width <pixels>  Downscale to fit width (preserves aspect ratio, no upscale)
              --crop <x,y,w,h>      Crop to region (clamped to valid area)
              --dedup-threshold <0-1> Skip if similar to last extracted frame
              --grayscale           Convert to grayscale (3x smaller file)
              --format <png|jpeg>   Output format (default: png)
              --quality <1-100>     JPEG quality (default: 80, only with --format jpeg)
              --ocr                 Extract text via Vision OCR instead of returning image
            """
    )

    @OptionGroup var globals: GlobalOptions

    @Option(name: .long, help: "Timestamp in seconds (e.g. 4.0)")
    var at: Double

    @Option(name: .long, help: "Path to video file (default: last recording from session)")
    var video: String?

    @Option(name: .long, help: "Output file path (default: auto-generated)")
    var output: String?

    @Option(name: .long, help: "Max width in pixels — downscale to fit (no upscale)")
    var maxWidth: Int?

    @Option(name: .long, help: "Crop region: x,y,width,height (clamped to frame bounds)")
    var crop: String?

    @Option(name: .long, help: "Skip if similarity to last frame >= threshold (0.0-1.0)")
    var dedupThreshold: Double?

    @Flag(name: .long, help: "Convert to grayscale (reduces file size ~3x)")
    var grayscale: Bool = false

    @Option(name: .long, help: "Output format: png (default) or jpeg")
    var format: String?

    @Option(name: .long, help: "JPEG quality 1-100 (default: 80, only with --format jpeg)")
    var quality: Int?

    @Flag(name: .long, help: "Extract text via Vision OCR (returns texts array instead of image)")
    var ocr: Bool = false

    struct OcrTextBlock: Codable {
        let text: String
        let x: Int
        let y: Int
        let width: Int
        let height: Int
        let confidence: Double
    }

    struct FrameResult: Codable {
        let path: String
        let timestamp: Double
        let source: String  // "live" or "video"
        let success: Bool
        let width: Int?
        let height: Int?
        let skipped: Bool?
        let reason: String?
        let similarity: Double?
        let texts: [OcrTextBlock]?
    }

    func run() throws {
        let store = SessionStore()
        var session = store.load()

        guard at >= 0 else {
            Output.printError(code: "INVALID_ARGS", message: "Timestamp must be >= 0",
                            hint: "Example: agent-swift record frame --at 4.0", useJson: globals.useJson)
            throw ExitCode(2)
        }

        if let threshold = dedupThreshold {
            guard threshold >= 0 && threshold <= 1.0 else {
                Output.printError(code: "INVALID_ARGS", message: "dedup-threshold must be between 0.0 and 1.0",
                                hint: "Example: --dedup-threshold 0.95", useJson: globals.useJson)
                throw ExitCode(2)
            }
        }

        if let cropStr = crop {
            let parts = cropStr.split(separator: ",")
            guard parts.count == 4, parts.allSatisfy({ Int($0) != nil }) else {
                Output.printError(code: "INVALID_ARGS", message: "crop format must be x,y,width,height (integers)",
                                hint: "Example: --crop 0,200,1206,800", useJson: globals.useJson)
                throw ExitCode(2)
            }
        }

        if let fmt = format {
            guard fmt == "png" || fmt == "jpeg" else {
                Output.printError(code: "INVALID_ARGS", message: "format must be 'png' or 'jpeg'",
                                hint: "Example: --format jpeg --quality 60", useJson: globals.useJson)
                throw ExitCode(2)
            }
        }

        if let q = quality {
            guard q >= 1 && q <= 100 else {
                Output.printError(code: "INVALID_ARGS", message: "quality must be between 1 and 100",
                                hint: "Example: --quality 80", useJson: globals.useJson)
                throw ExitCode(2)
            }
            guard format == "jpeg" else {
                Output.printError(code: "INVALID_ARGS", message: "--quality requires --format jpeg",
                                hint: "Example: --format jpeg --quality 60", useJson: globals.useJson)
                throw ExitCode(2)
            }
        }

        // Check if ffmpeg is available
        guard Self.isFfmpegAvailable() else {
            Output.printError(code: "FFMPEG_NOT_FOUND", message: "ffmpeg is not installed",
                            hint: "Install with: brew install ffmpeg", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Determine output path
        let sessionDir = Self.resolveSessionDir()
        try FileManager.default.createDirectory(atPath: sessionDir, withIntermediateDirectories: true)
        let outputPath = output ?? "\(sessionDir)/frame-\(String(format: "%.1f", at))s.png"

        if let recording = session.recording {
            if kill(recording.pid, 0) == 0 {
                try extractLiveFrame(session: session, outputPath: outputPath, store: store)
                return
            }
        }

        // Video resolution: --video flag > active recording > lastVideoPath > error
        let resolvedVideo: String
        if let explicit = video {
            resolvedVideo = explicit
        } else if let recordingPath = session.recording?.videoPath {
            resolvedVideo = recordingPath
        } else if let lastPath = session.lastVideoPath {
            resolvedVideo = lastPath
        } else {
            Output.printError(code: "NO_VIDEO", message: "No recording video found",
                            hint: "Use --video <path> or run record start/stop first", useJson: globals.useJson)
            throw ExitCode(2)
        }

        guard FileManager.default.fileExists(atPath: resolvedVideo) else {
            Output.printError(code: "VIDEO_NOT_FOUND", message: "Video file does not exist: \(resolvedVideo)",
                            hint: "Check the path or start a new recording", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Extract frame
        try Self.extractFrame(from: resolvedVideo, at: at, to: outputPath, useJson: globals.useJson)

        // Apply crop
        if let cropStr = crop {
            try Self.applyCrop(to: outputPath, cropStr: cropStr)
        }

        // Apply grayscale
        if grayscale {
            Self.applyGrayscale(to: outputPath)
        }

        // Apply resize
        if let maxW = maxWidth {
            Self.applyResize(to: outputPath, maxWidth: maxW)
        }

        // Apply format conversion
        var finalPath = outputPath
        if format == "jpeg" {
            finalPath = Self.convertToJpeg(path: outputPath, quality: quality ?? 80)
        }

        // Dedup check
        if let threshold = dedupThreshold, let lastFrame = session.lastFramePath,
           FileManager.default.fileExists(atPath: lastFrame) {
            let similarity = Self.computeSimilarity(file1: lastFrame, file2: finalPath)
            if similarity >= threshold {
                try? FileManager.default.removeItem(atPath: finalPath)
                let result = FrameResult(path: finalPath, timestamp: at, source: "video", success: true,
                                        width: nil, height: nil, skipped: true, reason: "duplicate", similarity: similarity, texts: nil)
                if globals.useJson {
                    print(Output.json(result))
                } else {
                    print("Skipped (similarity \(String(format: "%.2f", similarity)) >= \(threshold))")
                }
                return
            }
        }

        // OCR
        let ocrTexts: [OcrTextBlock]? = ocr ? Self.performOCR(imagePath: finalPath) : nil

        // Get dimensions
        let dims = Self.getImageDimensions(path: finalPath)

        // Update lastFramePath
        session.lastFramePath = finalPath
        try store.save(session)

        let result = FrameResult(path: finalPath, timestamp: at, source: "video", success: true,
                                width: dims?.0, height: dims?.1, skipped: false, reason: nil, similarity: nil, texts: ocrTexts)
        if globals.useJson {
            print(Output.json(result))
        } else {
            var msg = "Frame extracted at \(at)s → \(finalPath)"
            if let (w, h) = dims { msg += " (\(w)×\(h))" }
            if let texts = ocrTexts { msg += " [\(texts.count) text blocks]" }
            print(msg)
        }
    }

    private func extractLiveFrame(session: SessionData, outputPath: String, store: SessionStore) throws {
        let screenshotPath = outputPath
        if session.isSimulatorMode, let udid = session.simulatorUDID {
            let bridge = SimulatorBridge(udid: udid)
            do { try bridge.screenshot(to: screenshotPath) } catch {
                Output.printError(code: "LIVE_FRAME_FAILED", message: "Failed to capture live frame: \(error)",
                                hint: nil, useJson: globals.useJson)
                throw ExitCode(2)
            }
        } else if session.isMirrorMode {
            let mirror = MirrorBridge()
            do { try mirror.screenshot(to: screenshotPath) } catch {
                Output.printError(code: "LIVE_FRAME_FAILED", message: "Failed to capture live frame: \(error)",
                                hint: nil, useJson: globals.useJson)
                throw ExitCode(2)
            }
        } else if let pid = session.pid {
            let success = AXClient.captureScreenshot(pid: pid, path: screenshotPath)
            guard success else {
                Output.printError(code: "LIVE_FRAME_FAILED", message: "Failed to capture live frame",
                                hint: nil, useJson: globals.useJson)
                throw ExitCode(2)
            }
        } else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session for live capture",
                            hint: nil, useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Apply processing to live frames too
        if let cropStr = crop {
            try Self.applyCrop(to: screenshotPath, cropStr: cropStr)
        }
        if grayscale {
            Self.applyGrayscale(to: screenshotPath)
        }
        if let maxW = maxWidth {
            Self.applyResize(to: screenshotPath, maxWidth: maxW)
        }
        var liveFinalPath = screenshotPath
        if format == "jpeg" {
            liveFinalPath = Self.convertToJpeg(path: screenshotPath, quality: quality ?? 80)
        }

        let ocrTexts: [OcrTextBlock]? = ocr ? Self.performOCR(imagePath: liveFinalPath) : nil
        let dims = Self.getImageDimensions(path: liveFinalPath)
        var updatedSession = session
        updatedSession.lastFramePath = liveFinalPath
        try store.save(updatedSession)

        let result = FrameResult(path: liveFinalPath, timestamp: at, source: "live", success: true,
                                width: dims?.0, height: dims?.1, skipped: false, reason: nil, similarity: nil, texts: ocrTexts)
        if globals.useJson {
            print(Output.json(result))
        } else {
            var msg = "Live frame captured → \(liveFinalPath)"
            if let texts = ocrTexts { msg += " [\(texts.count) text blocks]" }
            print(msg)
        }
    }

    // MARK: - Frame processing helpers (static for reuse by RecordFramesCommand)

    static func resolveSessionDir() -> String {
        if let home = ProcessInfo.processInfo.environment["AGENT_SWIFT_HOME"] {
            return home
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agent-swift").path
    }

    static func extractFrame(from video: String, at timestamp: Double, to outputPath: String, useJson: Bool) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ffmpeg", "-y", "-ss", String(timestamp), "-i", video, "-frames:v", "1", "-update", "1", outputPath]
        process.standardOutput = FileHandle.nullDevice
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            Output.printError(code: "FRAME_EXTRACT_FAILED", message: "Failed to run ffmpeg: \(error.localizedDescription)",
                            hint: nil, useJson: useJson)
            throw ExitCode(2)
        }
        guard process.terminationStatus == 0, FileManager.default.fileExists(atPath: outputPath) else {
            let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let stderrText = String(data: stderrData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let lastLine = stderrText.components(separatedBy: "\n").last ?? ""
            let hint = lastLine.isEmpty
                ? "Video: \(video) — check if timestamp \(timestamp)s is within video duration"
                : "ffmpeg: \(lastLine)"
            Output.printError(code: "FRAME_EXTRACT_FAILED", message: "ffmpeg failed to extract frame at \(timestamp)s from \(video)",
                            hint: hint, useJson: useJson)
            throw ExitCode(2)
        }
    }

    static func applyResize(to path: String, maxWidth: Int) {
        // sips -Z resizes to fit within a square, but we want max-width only
        // Get current dimensions first
        guard let (w, _) = getImageDimensions(path: path), w > maxWidth else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
        process.arguments = ["--resampleWidth", String(maxWidth), path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    static func applyCrop(to path: String, cropStr: String) throws {
        let parts = cropStr.split(separator: ",").compactMap { Int($0) }
        guard parts.count == 4 else { return }
        var x = parts[0], y = parts[1], w = parts[2], h = parts[3]

        // Get current dimensions and clamp
        if let (imgW, imgH) = getImageDimensions(path: path) {
            x = max(0, min(x, imgW - 1))
            y = max(0, min(y, imgH - 1))
            w = min(w, imgW - x)
            h = min(h, imgH - y)
        }
        guard w > 0 && h > 0 else { return }

        // sips crop: --cropToHeightWidth <h> <w> removes from bottom-right,
        // then --cropOffset <y> <x> shifts the crop origin
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
        process.arguments = ["--cropToHeightWidth", String(h), String(w), "--cropOffset", String(y), String(x), path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
    }

    static func getImageDimensions(path: String) -> (Int, Int)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
        process.arguments = ["-g", "pixelWidth", "-g", "pixelHeight", path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            var width: Int?, height: Int?
            for line in output.components(separatedBy: "\n") {
                if line.contains("pixelWidth") {
                    width = Int(line.components(separatedBy: ":").last?.trimmingCharacters(in: .whitespaces) ?? "")
                } else if line.contains("pixelHeight") {
                    height = Int(line.components(separatedBy: ":").last?.trimmingCharacters(in: .whitespaces) ?? "")
                }
            }
            if let w = width, let h = height { return (w, h) }
        } catch {}
        return nil
    }

    static func computeSimilarity(file1: String, file2: String) -> Double {
        // Thumbnail-based comparison: resize both to 32x32, compare pixel data
        let tmpDir = NSTemporaryDirectory()
        let thumb1 = "\(tmpDir)/dedup-thumb1.png"
        let thumb2 = "\(tmpDir)/dedup-thumb2.png"
        defer {
            try? FileManager.default.removeItem(atPath: thumb1)
            try? FileManager.default.removeItem(atPath: thumb2)
        }

        // Create thumbnails with sips
        for (src, dst) in [(file1, thumb1), (file2, thumb2)] {
            try? FileManager.default.copyItem(atPath: src, toPath: dst)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
            process.arguments = ["-Z", "32", dst]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }

        // Load both as NSImage and compare pixel data
        guard let img1 = NSImage(contentsOfFile: thumb1),
              let img2 = NSImage(contentsOfFile: thumb2),
              let rep1 = img1.tiffRepresentation.flatMap({ NSBitmapImageRep(data: $0) }),
              let rep2 = img2.tiffRepresentation.flatMap({ NSBitmapImageRep(data: $0) }) else {
            return 0.0
        }

        let w = min(rep1.pixelsWide, rep2.pixelsWide)
        let h = min(rep1.pixelsHigh, rep2.pixelsHigh)
        guard w > 0 && h > 0 else { return 0.0 }

        var totalDiff: Double = 0
        var pixelCount = 0
        for y in 0..<h {
            for x in 0..<w {
                guard let c1 = rep1.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      let c2 = rep2.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let dr = abs(c1.redComponent - c2.redComponent)
                let dg = abs(c1.greenComponent - c2.greenComponent)
                let db = abs(c1.blueComponent - c2.blueComponent)
                totalDiff += Double(dr + dg + db) / 3.0
                pixelCount += 1
            }
        }
        guard pixelCount > 0 else { return 0.0 }
        return 1.0 - (totalDiff / Double(pixelCount))
    }

    static func performOCR(imagePath: String) -> [OcrTextBlock] {
        guard let image = NSImage(contentsOfFile: imagePath),
              let tiffData = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData),
              let cgImage = bitmap.cgImage else {
            return []
        }

        let imgWidth = cgImage.width
        let imgHeight = cgImage.height

        var results: [OcrTextBlock] = []
        let request = VNRecognizeTextRequest { request, error in
            guard let observations = request.results as? [VNRecognizedTextObservation] else { return }
            for observation in observations {
                guard let candidate = observation.topCandidates(1).first else { continue }
                let bbox = observation.boundingBox
                // Vision: normalized (0-1), origin at bottom-left → pixel coords, origin at top-left
                let x = Int(bbox.origin.x * Double(imgWidth))
                let y = Int(Double(imgHeight) - (bbox.origin.y + bbox.height) * Double(imgHeight))
                let w = Int(bbox.width * Double(imgWidth))
                let h = Int(bbox.height * Double(imgHeight))
                results.append(OcrTextBlock(
                    text: candidate.string,
                    x: x, y: y, width: w, height: h,
                    confidence: Double(candidate.confidence)
                ))
            }
        }
        request.recognitionLevel = .accurate

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform([request])

        // Sort top-to-bottom, left-to-right
        results.sort { ($0.y, $0.x) < ($1.y, $1.x) }
        return results
    }

    static func applyGrayscale(to path: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
        process.arguments = ["--matchTo", "/System/Library/ColorSync/Profiles/Generic Gray Profile.icc", path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    static func convertToJpeg(path: String, quality: Int) -> String {
        // Change extension from .png to .jpg
        let jpegPath: String
        if path.hasSuffix(".png") {
            jpegPath = String(path.dropLast(4)) + ".jpg"
        } else {
            jpegPath = path + ".jpg"
        }
        // Copy then convert (sips modifies in-place)
        try? FileManager.default.copyItem(atPath: path, toPath: jpegPath)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
        process.arguments = ["--setProperty", "format", "jpeg", "--setProperty", "formatOptions", String(quality), jpegPath]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
        // Remove original PNG
        try? FileManager.default.removeItem(atPath: path)
        return jpegPath
    }

    static func isFfmpegAvailable() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ffmpeg", "-version"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}

struct RecordStatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Show recording state")

    @OptionGroup var globals: GlobalOptions

    struct StatusResult: Codable {
        let active: Bool
        let sessionId: String?
        let videoPath: String?
        let startTime: String?
        let elapsedSeconds: Double?
        let mode: String?
    }

    func run() throws {
        let store = SessionStore()
        let session = store.load()

        if let recording = session.recording {
            let isAlive = kill(recording.pid, 0) == 0
            var elapsed: Double? = nil
            if let startDate = ISO8601DateFormatter().date(from: recording.startTime) {
                elapsed = Date().timeIntervalSince(startDate)
            }

            if isAlive {
                let result = StatusResult(
                    active: true,
                    sessionId: recording.sessionId,
                    videoPath: recording.videoPath,
                    startTime: recording.startTime,
                    elapsedSeconds: elapsed,
                    mode: recording.mode
                )
                if globals.useJson {
                    print(Output.json(result))
                } else {
                    print("Recording active (session: \(recording.sessionId), mode: \(recording.mode))")
                    if let e = elapsed {
                        print("Elapsed: \(String(format: "%.1f", e))s")
                    }
                    print("Video: \(recording.videoPath)")
                }
            } else {
                // Process dead but recording wasn't cleaned up
                let result = StatusResult(active: false, sessionId: recording.sessionId,
                                         videoPath: recording.videoPath, startTime: recording.startTime,
                                         elapsedSeconds: nil, mode: recording.mode)
                if globals.useJson {
                    print(Output.json(result))
                } else {
                    print("Recording inactive (stale session: \(recording.sessionId))")
                    print("Video may be at: \(recording.videoPath)")
                }
            }
        } else {
            let result = StatusResult(active: false, sessionId: nil, videoPath: nil,
                                     startTime: nil, elapsedSeconds: nil, mode: nil)
            if globals.useJson {
                print(Output.json(result))
            } else {
                print("No active recording")
            }
        }
    }
}

// MARK: - Batch frame extraction

struct RecordFramesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "frames",
        abstract: "Extract multiple frames from a video",
        discussion: """
            Batch frame extraction with optional dedup, resize, and OCR.
            Use --every for regular intervals, --at for specific timestamps,
            or --keyframes for automatic scene-change detection.
            """
    )

    @OptionGroup var globals: GlobalOptions

    @Option(name: .long, help: "Path to video file (required)")
    var video: String

    @Option(name: .long, help: "Extract one frame every N seconds")
    var every: Double?

    @Option(name: .long, help: "Specific timestamps (comma-separated, e.g. 1.0,5.0,10.0)")
    var at: String?

    @Flag(name: .long, help: "Auto-detect scene changes (mutually exclusive with --every/--at)")
    var keyframes: Bool = false

    @Option(name: .long, help: "Max width in pixels — downscale to fit (no upscale)")
    var maxWidth: Int?

    @Option(name: .long, help: "Skip if similarity to previous frame >= threshold (0.0-1.0)")
    var dedupThreshold: Double?

    @Option(name: .long, help: "Output directory (default: session dir)")
    var outputDir: String?

    @Flag(name: .long, help: "Convert to grayscale (reduces file size ~3x)")
    var grayscale: Bool = false

    @Option(name: .long, help: "Output format: png (default) or jpeg")
    var format: String?

    @Option(name: .long, help: "JPEG quality 1-100 (default: 80, only with --format jpeg)")
    var quality: Int?

    @Flag(name: .long, help: "Extract text via Vision OCR for each frame")
    var ocr: Bool = false

    struct BatchFrameEntry: Codable {
        let path: String
        let timestamp: Double
        let skipped: Bool
        let width: Int?
        let height: Int?
        let similarity: Double?
        let texts: [RecordFrameCommand.OcrTextBlock]?
    }

    struct BatchResult: Codable {
        let video: String
        let frames: [BatchFrameEntry]
        let extracted: Int
        let skipped: Int
        let total: Int
        let totalScanned: Int?
    }

    func run() throws {
        guard FileManager.default.fileExists(atPath: video) else {
            Output.printError(code: "VIDEO_NOT_FOUND", message: "Video file does not exist: \(video)",
                            hint: "Check the path", useJson: globals.useJson)
            throw ExitCode(2)
        }

        guard RecordFrameCommand.isFfmpegAvailable() else {
            Output.printError(code: "FFMPEG_NOT_FOUND", message: "ffmpeg is not installed",
                            hint: "Install with: brew install ffmpeg", useJson: globals.useJson)
            throw ExitCode(2)
        }

        if let fmt = format {
            guard fmt == "png" || fmt == "jpeg" else {
                Output.printError(code: "INVALID_ARGS", message: "format must be 'png' or 'jpeg'",
                                hint: "Example: --format jpeg --quality 60", useJson: globals.useJson)
                throw ExitCode(2)
            }
        }

        if let q = quality {
            guard q >= 1 && q <= 100 else {
                Output.printError(code: "INVALID_ARGS", message: "quality must be between 1 and 100",
                                hint: "Example: --quality 80", useJson: globals.useJson)
                throw ExitCode(2)
            }
            guard format == "jpeg" else {
                Output.printError(code: "INVALID_ARGS", message: "--quality requires --format jpeg",
                                hint: "Example: --format jpeg --quality 60", useJson: globals.useJson)
                throw ExitCode(2)
            }
        }

        // Get video duration
        guard let duration = RecordStopCommand.getVideoDuration(path: video) else {
            Output.printError(code: "VIDEO_READ_FAILED", message: "Could not read video duration",
                            hint: "Check if the video file is valid", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Keyframes mode vs timestamp mode
        if keyframes {
            guard every == nil && at == nil else {
                Output.printError(code: "INVALID_ARGS", message: "--keyframes is mutually exclusive with --every and --at",
                                hint: "Use --keyframes alone, or --every/--at without --keyframes", useJson: globals.useJson)
                throw ExitCode(2)
            }
            try runKeyframeExtraction(duration: duration)
            return
        }

        // Build timestamp list
        var timestamps: [Double] = []
        if let everyN = every {
            guard everyN > 0 else {
                Output.printError(code: "INVALID_ARGS", message: "--every must be > 0",
                                hint: "Example: --every 2.0", useJson: globals.useJson)
                throw ExitCode(2)
            }
            var t = 0.0
            while t < duration {
                timestamps.append(t)
                t += everyN
            }
        } else if let atStr = at {
            timestamps = atStr.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard !timestamps.isEmpty else {
                Output.printError(code: "INVALID_ARGS", message: "No valid timestamps in --at",
                                hint: "Example: --at 1.0,5.0,10.0", useJson: globals.useJson)
                throw ExitCode(2)
            }
        } else {
            Output.printError(code: "INVALID_ARGS", message: "Specify --every, --at, or --keyframes",
                            hint: "Example: --every 2.0 or --at 1.0,5.0,10.0 or --keyframes", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Determine output directory
        let outDir = outputDir ?? RecordFrameCommand.resolveSessionDir()
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        var results: [BatchFrameEntry] = []
        var lastExtractedPath: String? = nil
        var extractedCount = 0
        var skippedCount = 0

        for ts in timestamps {
            let outputPath = "\(outDir)/frame-\(String(format: "%.1f", ts))s.png"

            do {
                try RecordFrameCommand.extractFrame(from: video, at: ts, to: outputPath, useJson: globals.useJson)
            } catch {
                continue
            }

            // Apply crop (if crop were supported on batch — currently not, reserved for single frame)

            // Apply grayscale
            if grayscale {
                RecordFrameCommand.applyGrayscale(to: outputPath)
            }

            // Apply resize
            if let maxW = maxWidth {
                RecordFrameCommand.applyResize(to: outputPath, maxWidth: maxW)
            }

            // Apply format conversion
            var finalPath = outputPath
            if format == "jpeg" {
                finalPath = RecordFrameCommand.convertToJpeg(path: outputPath, quality: quality ?? 80)
            }

            // Dedup check
            if let threshold = dedupThreshold, let lastPath = lastExtractedPath,
               FileManager.default.fileExists(atPath: lastPath) {
                let similarity = RecordFrameCommand.computeSimilarity(file1: lastPath, file2: finalPath)
                if similarity >= threshold {
                    try? FileManager.default.removeItem(atPath: finalPath)
                    results.append(BatchFrameEntry(path: finalPath, timestamp: ts, skipped: true,
                                                   width: nil, height: nil, similarity: similarity, texts: nil))
                    skippedCount += 1
                    continue
                }
            }

            // OCR
            let ocrTexts: [RecordFrameCommand.OcrTextBlock]? = ocr ? RecordFrameCommand.performOCR(imagePath: finalPath) : nil

            let dims = RecordFrameCommand.getImageDimensions(path: finalPath)
            results.append(BatchFrameEntry(path: finalPath, timestamp: ts, skipped: false,
                                           width: dims?.0, height: dims?.1, similarity: nil, texts: ocrTexts))
            lastExtractedPath = finalPath
            extractedCount += 1
        }

        let batchResult = BatchResult(video: video, frames: results, extracted: extractedCount,
                                      skipped: skippedCount, total: results.count, totalScanned: nil)
        if globals.useJson {
            print(Output.json(batchResult))
        } else {
            print("Extracted \(extractedCount) frames, skipped \(skippedCount) (total \(results.count))")
            for f in results where !f.skipped {
                var line = "  \(String(format: "%.1f", f.timestamp))s → \(f.path)"
                if let w = f.width, let h = f.height { line += " (\(w)×\(h))" }
                if let texts = f.texts { line += " [\(texts.count) texts]" }
                print(line)
            }
        }
    }

    private func runKeyframeExtraction(duration: Double) throws {
        let scanInterval = 0.5  // Scan every 0.5 seconds
        let threshold = dedupThreshold ?? 0.92  // Default keyframe threshold

        let outDir = outputDir ?? RecordFrameCommand.resolveSessionDir()
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        var results: [BatchFrameEntry] = []
        var lastExtractedPath: String? = nil
        var extractedCount = 0
        var skippedCount = 0
        var totalScanned = 0

        var t = 0.0
        while t < duration {
            totalScanned += 1
            let tmpPath = "\(outDir)/keyframe-scan-\(String(format: "%.1f", t))s.png"

            do {
                try RecordFrameCommand.extractFrame(from: video, at: t, to: tmpPath, useJson: globals.useJson)
            } catch {
                t += scanInterval
                continue
            }

            var shouldExtract = false

            if lastExtractedPath == nil {
                // Always extract first frame
                shouldExtract = true
            } else if let lastPath = lastExtractedPath, FileManager.default.fileExists(atPath: lastPath) {
                let similarity = RecordFrameCommand.computeSimilarity(file1: lastPath, file2: tmpPath)
                if similarity < threshold {
                    shouldExtract = true
                }
            }

            if shouldExtract {
                let finalName = "keyframe-\(String(format: "%.1f", t))s.png"
                let outputPath = "\(outDir)/\(finalName)"
                if tmpPath != outputPath {
                    try? FileManager.default.removeItem(atPath: outputPath)
                    try FileManager.default.moveItem(atPath: tmpPath, toPath: outputPath)
                }

                // Apply processing
                if grayscale {
                    RecordFrameCommand.applyGrayscale(to: outputPath)
                }
                if let maxW = maxWidth {
                    RecordFrameCommand.applyResize(to: outputPath, maxWidth: maxW)
                }
                var finalPath = outputPath
                if format == "jpeg" {
                    finalPath = RecordFrameCommand.convertToJpeg(path: outputPath, quality: quality ?? 80)
                }

                let ocrTexts: [RecordFrameCommand.OcrTextBlock]? = ocr ? RecordFrameCommand.performOCR(imagePath: finalPath) : nil
                let dims = RecordFrameCommand.getImageDimensions(path: finalPath)
                results.append(BatchFrameEntry(path: finalPath, timestamp: t, skipped: false,
                                               width: dims?.0, height: dims?.1, similarity: nil, texts: ocrTexts))
                lastExtractedPath = finalPath
                extractedCount += 1
            } else {
                try? FileManager.default.removeItem(atPath: tmpPath)
                skippedCount += 1
            }

            t += scanInterval
        }

        // Always extract last frame if not already extracted
        let lastTs = max(0, duration - 0.1)
        if let lastResult = results.last, lastResult.timestamp < lastTs - scanInterval {
            let tmpPath = "\(outDir)/keyframe-scan-last.png"
            do {
                try RecordFrameCommand.extractFrame(from: video, at: lastTs, to: tmpPath, useJson: globals.useJson)
                let outputPath = "\(outDir)/keyframe-\(String(format: "%.1f", lastTs))s.png"
                try? FileManager.default.removeItem(atPath: outputPath)
                try FileManager.default.moveItem(atPath: tmpPath, toPath: outputPath)

                if grayscale { RecordFrameCommand.applyGrayscale(to: outputPath) }
                if let maxW = maxWidth { RecordFrameCommand.applyResize(to: outputPath, maxWidth: maxW) }
                var finalPath = outputPath
                if format == "jpeg" {
                    finalPath = RecordFrameCommand.convertToJpeg(path: outputPath, quality: quality ?? 80)
                }

                let ocrTexts: [RecordFrameCommand.OcrTextBlock]? = ocr ? RecordFrameCommand.performOCR(imagePath: finalPath) : nil
                let dims = RecordFrameCommand.getImageDimensions(path: finalPath)
                results.append(BatchFrameEntry(path: finalPath, timestamp: lastTs, skipped: false,
                                               width: dims?.0, height: dims?.1, similarity: nil, texts: ocrTexts))
                extractedCount += 1
                totalScanned += 1
            } catch {
                // Last frame extraction failed — not critical
            }
        }

        let batchResult = BatchResult(video: video, frames: results, extracted: extractedCount,
                                      skipped: skippedCount, total: results.count, totalScanned: totalScanned)
        if globals.useJson {
            print(Output.json(batchResult))
        } else {
            print("Keyframes: extracted \(extractedCount), skipped \(skippedCount) (scanned \(totalScanned) at \(scanInterval)s intervals)")
            for f in results {
                var line = "  \(String(format: "%.1f", f.timestamp))s → \(f.path)"
                if let w = f.width, let h = f.height { line += " (\(w)×\(h))" }
                if let texts = f.texts { line += " [\(texts.count) texts]" }
                print(line)
            }
        }
    }
}

// MARK: - MenuBar

struct MenuBarCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "menubar",
        abstract: "Interact with menu bar items",
        subcommands: [MenuBarListCommand.self, MenuBarOpenCommand.self]
    )
}

struct MenuBarListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List menu bar items for connected app")

    @OptionGroup var globals: GlobalOptions

    struct MenuBarItem: Codable {
        let ref: String
        let title: String?
        let role: String
        let enabled: Bool
        let subrole: String?
    }

    struct MenuBarListResult: Codable {
        let items: [MenuBarItem]
        let source: String
    }

    func run() throws {
        let session = SessionStore().load()

        guard session.isConnected, let pid = session.pid else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        guard AXClient.isProcessRunning(pid: pid) else {
            Output.printError(code: "APP_NOT_RUNNING", message: "Target app (PID \(pid)) is no longer running",
                            hint: "Reconnect with: agent-swift connect", useJson: globals.useJson)
            throw ExitCode(2)
        }

        var items: [MenuBarItem] = []
        var refIndex = 1

        // Walk the app's AX tree for menu bar items
        let root = AXClient.appElement(pid: pid)
        let tree = AXClient.walkTree(element: root)
        let allNodes = AXClient.flattenTree(tree)
        let menuNodes = allNodes.filter { node in
            let menuRoles = Set(["AXMenuBar", "AXMenuBarItem", "AXMenuItem", "AXMenu"])
            return menuRoles.contains(node.role)
        }

        for node in menuNodes {
            items.append(MenuBarItem(
                ref: "@e\(refIndex)",
                title: node.displayLabel?.isEmpty == false ? node.displayLabel : nil,
                role: node.role,
                enabled: node.enabled,
                subrole: node.subrole
            ))
            refIndex += 1
        }

        // Also check system-wide for status items owned by this app
        let systemWide = AXUIElementCreateSystemWide()
        var systemMenuCount = 0
        // Try to find status items via the app's menu bar 2 (status bar area)
        var menuBars: CFTypeRef?
        AXUIElementCopyAttributeValue(root, "AXExtrasMenuBar" as CFString, &menuBars)
        if let extras = menuBars {
            let extrasElement = extras as! AXUIElement
            let extrasTree = AXClient.walkTree(element: extrasElement)
            let extrasNodes = AXClient.flattenTree(extrasTree)
            for node in extrasNodes {
                items.append(MenuBarItem(
                    ref: "@e\(refIndex)",
                    title: node.displayLabel?.isEmpty == false ? node.displayLabel : nil,
                    role: node.role,
                    enabled: node.enabled,
                    subrole: node.subrole
                ))
                refIndex += 1
                systemMenuCount += 1
            }
        }
        _ = systemWide

        let result = MenuBarListResult(
            items: items,
            source: systemMenuCount > 0 ? "app+extras" : "app"
        )

        if globals.useJson {
            print(Output.json(result))
        } else {
            if items.isEmpty {
                print("No menu bar items found")
            } else {
                for item in items {
                    let enabledStr = item.enabled ? "" : " [disabled]"
                    print("\(item.ref) [\(item.role)] \"\(item.title ?? "")\" \(enabledStr)")
                }
            }
        }
    }
}

struct MenuBarOpenCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "open", abstract: "Open a menu bar item by ref or title")

    @OptionGroup var globals: GlobalOptions

    @Argument(help: "Ref (@eN) or title of menu bar item to open")
    var target: String

    struct MenuBarOpenResult: Codable {
        let opened: String
        let menuItems: [MenuBarListCommand.MenuBarItem]
    }

    func run() throws {
        let store = SessionStore()
        var session = store.load()

        guard session.isConnected, let pid = session.pid else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        guard AXClient.isProcessRunning(pid: pid) else {
            Output.printError(code: "APP_NOT_RUNNING", message: "Target app (PID \(pid)) is no longer running",
                            hint: "Reconnect with: agent-swift connect", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let root = AXClient.appElement(pid: pid)

        // If target is @eN ref, use resolveRef to get the actual AXUIElement
        if target.hasPrefix("@e") || target.hasPrefix("e") {
            let resolved = try resolveRef(target.hasPrefix("@") ? target : "@\(target)",
                                          session: session, pid: pid, useJson: globals.useJson)

            let pressResult = AXUIElementPerformAction(resolved.element, kAXPressAction as CFString)
            guard pressResult == .success else {
                Output.printError(code: "ACTION_FAILED", message: "Failed to press menu item: \(target)",
                                hint: "Item may not support AXPress action", useJson: globals.useJson)
                throw ExitCode(2)
            }

            Thread.sleep(forTimeInterval: 0.2)

            // Re-walk to get expanded menu items
            let newTree = AXClient.walkTree(element: root)
            let newAllNodes = AXClient.flattenTree(newTree)
            let newMenuItems = newAllNodes.filter { n in
                n.role == "AXMenuItem" || n.role == "AXMenuItemCheckbox" || n.role == "AXMenuItemRadio"
            }

            var resultItems: [MenuBarListCommand.MenuBarItem] = []
            var refs: [String: SessionData.RefEntry] = session.refs
            let startIdx = (refs.count) + 1

            for (i, item) in newMenuItems.enumerated() {
                let ref = "e\(startIdx + i)"
                resultItems.append(MenuBarListCommand.MenuBarItem(
                    ref: "@\(ref)",
                    title: item.displayLabel?.isEmpty == false ? item.displayLabel : nil,
                    role: item.role,
                    enabled: item.enabled,
                    subrole: item.subrole
                ))
                refs[ref] = item.toRefEntry()
            }

            session.refs = refs
            session.lastSnapshotAt = ISO8601DateFormatter().string(from: Date())
            try store.save(session)

            let result = MenuBarOpenResult(
                opened: resolved.node.displayLabel ?? target,
                menuItems: resultItems
            )

            if globals.useJson {
                print(Output.json(result))
            } else {
                print("Opened: \(resolved.node.displayLabel ?? target)")
                for item in resultItems {
                    let enabledStr = item.enabled ? "" : " [disabled]"
                    print("  \(item.ref) [\(item.role)] \"\(item.title ?? "")\"\(enabledStr)")
                }
            }
            return
        }

        // Title-based search: collect AXUIElement objects alongside AXNode objects
        let tree = AXClient.walkTree(element: root)
        let allNodes = AXClient.flattenTree(tree)

        // Collect elements in the same order as flattenTree
        var elements: [AXUIElement] = []
        AXClient.collectElements(element: root, interactiveOnly: false, into: &elements)

        // Search in main tree nodes
        let lowerTarget = target.lowercased()
        var targetElement: AXUIElement? = nil
        var matchedLabel: String = target

        for (i, node) in allNodes.enumerated() {
            let menuRoles = Set(["AXMenuBarItem", "AXMenuItem"])
            guard menuRoles.contains(node.role) else { continue }
            if node.displayLabel?.lowercased() == lowerTarget ||
               node.title?.lowercased() == lowerTarget {
                if i < elements.count {
                    targetElement = elements[i]
                    matchedLabel = node.displayLabel ?? target
                }
                break
            }
        }

        // Also check extras menu bar if not found
        if targetElement == nil {
            var menuBars: CFTypeRef?
            AXUIElementCopyAttributeValue(root, "AXExtrasMenuBar" as CFString, &menuBars)
            if let extras = menuBars {
                let extrasElement = extras as! AXUIElement
                let extrasTree = AXClient.walkTree(element: extrasElement)
                let extrasNodes = AXClient.flattenTree(extrasTree)

                var extrasElements: [AXUIElement] = []
                AXClient.collectElements(element: extrasElement, interactiveOnly: false, into: &extrasElements)

                for (i, node) in extrasNodes.enumerated() {
                    let menuRoles = Set(["AXMenuBarItem", "AXMenuItem"])
                    guard menuRoles.contains(node.role) else { continue }
                    if node.displayLabel?.lowercased() == lowerTarget ||
                       node.title?.lowercased() == lowerTarget {
                        if i < extrasElements.count {
                            targetElement = extrasElements[i]
                            matchedLabel = node.displayLabel ?? target
                        }
                        break
                    }
                }
            }
        }

        guard let element = targetElement else {
            Output.printError(code: "NOT_FOUND", message: "Menu bar item not found: \(target)",
                            hint: "Run: agent-swift menubar list", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Perform AXPress to open the menu
        let pressResult = AXUIElementPerformAction(element, kAXPressAction as CFString)
        guard pressResult == .success else {
            Output.printError(code: "ACTION_FAILED", message: "Failed to press menu item: \(target)",
                            hint: "Item may not support AXPress action", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Brief pause for menu to expand
        Thread.sleep(forTimeInterval: 0.2)

        // Re-walk to get expanded menu items
        let newTree = AXClient.walkTree(element: root)
        let newAllNodes = AXClient.flattenTree(newTree)
        let newMenuItems = newAllNodes.filter { n in
            n.role == "AXMenuItem" || n.role == "AXMenuItemCheckbox" || n.role == "AXMenuItemRadio"
        }

        var resultItems: [MenuBarListCommand.MenuBarItem] = []
        var refs: [String: SessionData.RefEntry] = session.refs
        let startIdx = (refs.count) + 1

        for (i, item) in newMenuItems.enumerated() {
            let ref = "e\(startIdx + i)"
            resultItems.append(MenuBarListCommand.MenuBarItem(
                ref: "@\(ref)",
                title: item.displayLabel?.isEmpty == false ? item.displayLabel : nil,
                role: item.role,
                enabled: item.enabled,
                subrole: item.subrole
            ))
            refs[ref] = item.toRefEntry()
        }

        session.refs = refs
        session.lastSnapshotAt = ISO8601DateFormatter().string(from: Date())
        try store.save(session)

        let result = MenuBarOpenResult(
            opened: matchedLabel,
            menuItems: resultItems
        )

        if globals.useJson {
            print(Output.json(result))
        } else {
            print("Opened: \(matchedLabel)")
            for item in resultItems {
                let enabledStr = item.enabled ? "" : " [disabled]"
                print("  \(item.ref) [\(item.role)] \"\(item.title ?? "")\"\(enabledStr)")
            }
        }
    }
}

// MARK: - Collect Artifacts

struct CollectArtifactsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "collect-artifacts", abstract: "Collect diagnostic artifacts (doctor, status, snapshot, screenshot)")

    @OptionGroup var globals: GlobalOptions

    @Option(name: .long, help: "Bundle ID to connect to (if not already connected)")
    var bundleId: String?

    @Option(name: .long, help: "Output directory (default: /tmp/agent-swift-artifacts-<timestamp>)")
    var out: String?

    struct ArtifactFile: Codable {
        let name: String
        let path: String
        let size: Int
        var error: String?
    }

    struct ArtifactManifest: Codable {
        let timestamp: String
        let version: String
        let bundleId: String?
        let pid: Int?
        let directory: String
        let files: [ArtifactFile]
    }

    func run() throws {
        let session = SessionStore().load()

        // Resolve connection
        var activePid = session.pid
        var activeBundleId = session.bundleId

        if !session.isConnected {
            if let bid = bundleId {
                if let pid = AXClient.resolvePID(bundleId: bid) {
                    activePid = pid
                    activeBundleId = bid
                } else {
                    Output.printError(code: "APP_NOT_RUNNING", message: "App not running: \(bid)",
                                    hint: "Launch the app first", useJson: globals.useJson)
                    throw ExitCode(2)
                }
            } else {
                Output.printError(code: "NOT_CONNECTED", message: "No active session and no --bundle-id provided",
                                hint: "Run: agent-swift connect --bundle-id <id>", useJson: globals.useJson)
                throw ExitCode(2)
            }
        }

        let ts = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let outDir = out ?? "/tmp/agent-swift-artifacts-\(ts)"
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        var files: [ArtifactFile] = []

        // 1. Doctor
        do {
            var checks: [DoctorCommand.Check] = []
            let trusted = AXClient.isTrusted(prompt: false)
            checks.append(DoctorCommand.Check(name: "accessibility", status: trusted ? "pass" : "fail",
                                               message: trusted ? "Accessibility access granted" : "Accessibility access NOT granted"))
            let skylight = SkyLightBridge.shared
            checks.append(DoctorCommand.Check(name: "background_input", status: skylight.isAvailable ? "pass" : "warn",
                                               message: skylight.isAvailable ? "SkyLight available" : "SkyLight not available"))
            let doctorResult = DoctorCommand.DoctorResult(checks: checks, allPass: checks.allSatisfy { $0.status == "pass" })
            let doctorJson = Output.json(doctorResult)
            let doctorPath = "\(outDir)/doctor.json"
            try doctorJson.write(toFile: doctorPath, atomically: true, encoding: .utf8)
            let sz = try FileManager.default.attributesOfItem(atPath: doctorPath)[.size] as? Int ?? 0
            files.append(ArtifactFile(name: "doctor.json", path: doctorPath, size: sz))
        } catch {
            files.append(ArtifactFile(name: "doctor.json", path: "\(outDir)/doctor.json", size: 0, error: error.localizedDescription))
        }

        // 2. Status
        do {
            let statusJson = Output.json(session)
            let statusPath = "\(outDir)/status.json"
            try statusJson.write(toFile: statusPath, atomically: true, encoding: .utf8)
            let sz = try FileManager.default.attributesOfItem(atPath: statusPath)[.size] as? Int ?? 0
            files.append(ArtifactFile(name: "status.json", path: statusPath, size: sz))
        } catch {
            files.append(ArtifactFile(name: "status.json", path: "\(outDir)/status.json", size: 0, error: error.localizedDescription))
        }

        // 3. Snapshot
        do {
            if let pid = activePid {
                let root = AXClient.appElement(pid: pid)
                let tree = AXClient.walkTree(element: root)
                let allNodes = AXClient.flattenTree(tree).filter { $0.isInteractive }
                var elements: [(ref: String, node: AXNode)] = []
                for (i, node) in allNodes.enumerated() {
                    elements.append((ref: "e\(i + 1)", node: node))
                }
                let snapshotJson = SnapshotFormatter.formatJson(elements: elements)
                let snapshotPath = "\(outDir)/snapshot.json"
                try snapshotJson.write(toFile: snapshotPath, atomically: true, encoding: .utf8)
                let sz = try FileManager.default.attributesOfItem(atPath: snapshotPath)[.size] as? Int ?? 0
                files.append(ArtifactFile(name: "snapshot.json", path: snapshotPath, size: sz))
            }
        } catch {
            files.append(ArtifactFile(name: "snapshot.json", path: "\(outDir)/snapshot.json", size: 0, error: error.localizedDescription))
        }

        // 4. Screenshot
        do {
            let screenshotPath = "\(outDir)/screenshot.png"
            if let pid = activePid {
                let success = AXClient.captureScreenshot(pid: pid, path: screenshotPath)
                if success {
                    let sz = try FileManager.default.attributesOfItem(atPath: screenshotPath)[.size] as? Int ?? 0
                    files.append(ArtifactFile(name: "screenshot.png", path: screenshotPath, size: sz))
                } else {
                    files.append(ArtifactFile(name: "screenshot.png", path: screenshotPath, size: 0, error: "Screenshot capture failed"))
                }
            }
        } catch {
            files.append(ArtifactFile(name: "screenshot.png", path: "\(outDir)/screenshot.png", size: 0, error: error.localizedDescription))
        }

        // Write manifest
        let manifest = ArtifactManifest(
            timestamp: ISO8601DateFormatter().string(from: Date()),
            version: AgentSwift.configuration.version ?? "unknown",
            bundleId: activeBundleId,
            pid: activePid,
            directory: outDir,
            files: files
        )

        let manifestJson = Output.json(manifest)
        let manifestPath = "\(outDir)/manifest.json"
        try manifestJson.write(toFile: manifestPath, atomically: true, encoding: .utf8)

        if globals.useJson {
            print(manifestJson)
        } else {
            print("Artifacts collected in: \(outDir)")
            for file in files {
                let status = file.error == nil ? "✓" : "✗ \(file.error!)"
                print("  \(file.name) (\(file.size) bytes) \(status)")
            }
        }
    }
}

// MARK: - Schema

// CommandSchema is defined in AgentSwiftLib/Output/CommandSchema.swift

func allSchemas() -> [CommandSchema] { return [
    CommandSchema(name: "doctor", description: "Check prerequisites and diagnose issues",
        args: [], flags: [
            .init(name: "--target-app", type: "string", defaultValue: nil),
            .init(name: "--json", type: "bool", defaultValue: "false")
        ], exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "connect", description: "Connect to a macOS app, iOS Simulator, or iPhone Mirroring",
        args: [], flags: [
            .init(name: "--pid", type: "int", defaultValue: nil),
            .init(name: "--bundle-id", type: "string", defaultValue: nil),
            .init(name: "--simulator", type: "string", defaultValue: nil),
            .init(name: "--udid", type: "string", defaultValue: nil),
            .init(name: "--sim", type: "bool", defaultValue: "false"),
            .init(name: "--mirror", type: "bool", defaultValue: "false"),
            .init(name: "--json", type: "bool", defaultValue: "false")
        ], exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "disconnect", description: "Disconnect from app",
        args: [], flags: [.init(name: "--json", type: "bool", defaultValue: "false")],
        exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "status", description: "Show connection state",
        args: [], flags: [.init(name: "--json", type: "bool", defaultValue: "false")],
        exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "snapshot", description: "Capture element tree with refs",
        args: [], flags: [
            .init(name: "-i", type: "bool", defaultValue: "false"),
            .init(name: "--all", type: "bool", defaultValue: "false"),
            .init(name: "--visible-only", type: "bool", defaultValue: "false"),
            .init(name: "--nonzero-bounds", type: "bool", defaultValue: "false"),
            .init(name: "--role", type: "string", defaultValue: nil),
            .init(name: "--window-only", type: "bool", defaultValue: "false"),
            .init(name: "--fields", type: "string", defaultValue: nil),
            .init(name: "--ndjson", type: "bool", defaultValue: "false"),
            .init(name: "--json", type: "bool", defaultValue: "false")
        ], exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "press", description: "Press element by ref (uses coordinate click by default for correct overlay z-order; --prefer-ax for legacy AXPress behavior)",
        args: [.init(name: "ref", type: "string", required: true)],
        flags: [
            .init(name: "--background", type: "bool", defaultValue: "false"),
            .init(name: "--prefer-ax", type: "bool", defaultValue: "false"),
            .init(name: "--dry-run", type: "bool", defaultValue: "false"),
            .init(name: "--json", type: "bool", defaultValue: "false")
        ], exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "fill", description: "Enter text into element by ref",
        args: [.init(name: "ref", type: "string", required: true), .init(name: "text", type: "string", required: true)],
        flags: [
            .init(name: "--background", type: "bool", defaultValue: "false"),
            .init(name: "--dry-run", type: "bool", defaultValue: "false"),
            .init(name: "--json", type: "bool", defaultValue: "false")
        ], exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "get", description: "Read element property by ref (properties: text, type, role, identifier, help, attrs)",
        args: [.init(name: "property", type: "string", required: true), .init(name: "ref", type: "string", required: true)],
        flags: [.init(name: "--json", type: "bool", defaultValue: "false")],
        exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "find", description: "Find element by locator (supports compound: find role button text Open press)",
        args: [.init(name: "remaining", type: "string...", required: true)],
        flags: [.init(name: "--json", type: "bool", defaultValue: "false")],
        exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "screenshot", description: "Capture app screenshot",
        args: [.init(name: "path", type: "string", required: false)],
        flags: [.init(name: "--json", type: "bool", defaultValue: "false")],
        exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "is", description: "Assert element condition",
        args: [.init(name: "condition", type: "string", required: true), .init(name: "ref", type: "string", required: true)],
        flags: [.init(name: "--json", type: "bool", defaultValue: "false")],
        exitCodes: ["0": "assertion true", "1": "assertion false", "2": "error"]),
    CommandSchema(name: "wait", description: "Wait for condition or delay",
        args: [.init(name: "condition", type: "string", required: true), .init(name: "target", type: "string", required: false)],
        flags: [
            .init(name: "--timeout", type: "int", defaultValue: "5000"),
            .init(name: "--interval", type: "int", defaultValue: "250"),
            .init(name: "--json", type: "bool", defaultValue: "false")
        ], exitCodes: ["0": "success", "2": "error/timeout"]),
    CommandSchema(name: "scroll", description: "Scroll element or direction",
        args: [.init(name: "target", type: "string", required: true)],
        flags: [
            .init(name: "--amount", type: "int", defaultValue: "5"),
            .init(name: "--background", type: "bool", defaultValue: "false"),
            .init(name: "--dry-run", type: "bool", defaultValue: "false"),
            .init(name: "--json", type: "bool", defaultValue: "false")
        ], exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "click", description: "Click element or coordinates via CGEvent",
        args: [.init(name: "target", type: "string", required: true),
               .init(name: "y", type: "number", required: false)],
        flags: [
            .init(name: "--background", type: "bool", defaultValue: "false"),
            .init(name: "--dry-run", type: "bool", defaultValue: "false"),
            .init(name: "--json", type: "bool", defaultValue: "false")
        ], exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "type", description: "Type text into focused field",
        args: [.init(name: "text", type: "string", required: true)],
        flags: [
            .init(name: "--background", type: "bool", defaultValue: "false"),
            .init(name: "--dry-run", type: "bool", defaultValue: "false"),
            .init(name: "--json", type: "bool", defaultValue: "false")
        ], exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "swipe", description: "Swipe gesture by coordinates",
        args: [.init(name: "fromX", type: "number", required: true),
               .init(name: "fromY", type: "number", required: true),
               .init(name: "toX", type: "number", required: true),
               .init(name: "toY", type: "number", required: true)],
        flags: [
            .init(name: "--duration", type: "number", defaultValue: "0.3"),
            .init(name: "--dry-run", type: "bool", defaultValue: "false"),
            .init(name: "--json", type: "bool", defaultValue: "false")
        ], exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "record", description: "Screen video recording (start/stop/frame/frames/status). Workflow: record stop → get videoPath → record frame --video <path> --at <seconds>. Use record frames for batch extraction with --every, --at, or --keyframes. Token optimization: --ocr for text extraction, --grayscale/--format jpeg for smaller files, --keyframes for scene-change detection.",
        args: [],
        flags: [
            .init(name: "--at", type: "number", defaultValue: nil),
            .init(name: "--video", type: "string", defaultValue: nil),
            .init(name: "--output", type: "string", defaultValue: nil),
            .init(name: "--max-width", type: "int", defaultValue: nil),
            .init(name: "--crop", type: "string", defaultValue: nil),
            .init(name: "--dedup-threshold", type: "number", defaultValue: nil),
            .init(name: "--grayscale", type: "bool", defaultValue: "false"),
            .init(name: "--format", type: "string", defaultValue: "png"),
            .init(name: "--quality", type: "int", defaultValue: "80"),
            .init(name: "--ocr", type: "bool", defaultValue: "false"),
            .init(name: "--keyframes", type: "bool", defaultValue: "false"),
            .init(name: "--every", type: "number", defaultValue: nil),
            .init(name: "--output-dir", type: "string", defaultValue: nil),
            .init(name: "--json", type: "bool", defaultValue: "false")
        ], exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "menubar", description: "Interact with menu bar items (list/open). Use 'menubar list' to discover items, 'menubar open <ref-or-title>' to expand a menu and get its items.",
        args: [.init(name: "subcommand", type: "string", required: true)],
        flags: [.init(name: "--json", type: "bool", defaultValue: "false")],
        exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "collect-artifacts", description: "Collect diagnostic artifacts (doctor, status, snapshot, screenshot) into a directory",
        args: [], flags: [
            .init(name: "--bundle-id", type: "string", defaultValue: nil),
            .init(name: "--out", type: "string", defaultValue: nil),
            .init(name: "--json", type: "bool", defaultValue: "false")
        ], exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "dismiss", description: "Accept or cancel an iOS alert/dialog on a physical device (alias for alert accept/dismiss)",
        args: [], flags: [
            .init(name: "--action", type: "string", defaultValue: "accept"),
            .init(name: "--check", type: "bool", defaultValue: "false"),
            .init(name: "--json", type: "bool", defaultValue: "false")
        ], exitCodes: ["0": "success/alert-present", "1": "no-alert (--check only)", "2": "error"]),
    CommandSchema(name: "alert", description: "iOS alert/dialog handling — accept, dismiss, read text, check presence, list buttons",
        args: [.init(name: "subcommand", type: "string", required: true)],
        flags: [
            .init(name: "--json", type: "bool", defaultValue: "false")
        ], exitCodes: ["0": "success/alert-present", "1": "no-alert (check only)", "2": "error"]),
    CommandSchema(name: "permission", description: "Handle iOS permission dialog chains — grant or deny, with chained dialog support",
        args: [.init(name: "subcommand", type: "string", required: true)],
        flags: [
            .init(name: "--count", type: "int", defaultValue: "1"),
            .init(name: "--timeout", type: "int", defaultValue: "2000"),
            .init(name: "--json", type: "bool", defaultValue: "false")
        ], exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "setup-wda", description: "Install WebDriverAgent on a physical iOS device (required for alert accept/dismiss on permission dialogs)",
        args: [], flags: [
            .init(name: "--udid", type: "string", defaultValue: nil),
            .init(name: "--team-id", type: "string", defaultValue: "P83NR487HZ"),
            .init(name: "--json", type: "bool", defaultValue: "false")
        ], exitCodes: ["0": "success", "2": "error"]),
    CommandSchema(name: "schema", description: "Show command schema",
        args: [.init(name: "command", type: "string", required: false)],
        flags: [], exitCodes: ["0": "success", "2": "error"]),
]}

// MARK: - Dismiss

struct DismissCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "dismiss", abstract: "Accept or cancel an iOS alert/dialog on a physical device")

    @OptionGroup var globals: GlobalOptions

    @Option(name: .long, help: "Alert action: accept or cancel")
    var action: String = "accept"

    @Flag(name: .long, help: "Check if alert is present (exit 0 = yes, exit 1 = no)")
    var check = false

    struct DismissResult: Codable {
        let dismissed: Bool
        let action: String?
        let alertPresent: Bool?
    }

    func run() throws {
        let store = SessionStore()
        let session = store.load()

        guard session.isDeviceMode, let udid = session.deviceUDID else {
            Output.printError(code: "NOT_DEVICE_MODE",
                            message: "dismiss requires device mode — connect with: agent-swift connect --device",
                            hint: "Run: agent-swift connect --device", useJson: globals.useJson)
            throw ExitCode(2)
        }

        if globals.dryRun {
            let result = DismissResult(dismissed: false, action: check ? nil : action, alertPresent: nil)
            if globals.useJson { print(Output.json(result)) }
            else { print("[dry-run] Would \(check ? "check alert" : "\(action) alert") on device \(udid)") }
            return
        }

        let wda = DeviceWDA(udid: udid)

        if check {
            let present = wda.isAlertPresent()
            let result = DismissResult(dismissed: false, action: nil, alertPresent: present)
            if globals.useJson {
                print(Output.json(result))
            } else {
                print(present ? "Alert is present" : "No alert present")
            }
            if !present { throw ExitCode(1) }
            return
        }

        // Try WDA first, then DTX fallback
        do {
            if action == "cancel" {
                try wda.dismissAlert()
            } else {
                try wda.acceptAlert()
            }
            let result = DismissResult(dismissed: true, action: action, alertPresent: nil)
            if globals.useJson { print(Output.json(result)) }
            else { print("Alert \(action == "cancel" ? "dismissed" : "accepted")") }
        } catch let wdaErr as WDAError {
            // WDA failed — try DTX fallback: find alert button by label and press
            let bridge = DeviceBridge(udid: udid)
            do {
                let elements = try bridge.listElements()
                let targetLabel = action == "cancel" ? ["Cancel", "Don't Allow", "Deny", "Not Now"] : ["Allow", "OK", "Accept", "Continue", "Open"]
                if let button = elements.first(where: { el in
                    guard let label = el.label else { return false }
                    return targetLabel.contains(where: { label.localizedCaseInsensitiveContains($0) })
                }), let identifier = button.identifier {
                    try bridge.pressElement(identifier: identifier)
                    let result = DismissResult(dismissed: true, action: action, alertPresent: nil)
                    if globals.useJson { print(Output.json(result)) }
                    else { print("Alert \(action == "cancel" ? "dismissed" : "accepted") (via DTX)") }
                } else {
                    Output.printError(code: wdaErr.code, message: "No alert found to \(action)",
                                    hint: wdaErr.hint, useJson: globals.useJson)
                    throw ExitCode(2)
                }
            } catch let dtxErr as DeviceError {
                Output.printError(code: dtxErr.code, message: dtxErr.description,
                                hint: dtxErr.hint, useJson: globals.useJson)
                throw ExitCode(2)
            }
        }
    }
}

// MARK: - Alert

struct AlertCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "alert",
        abstract: "iOS alert/dialog handling — accept, dismiss, read text, check presence, list buttons",
        subcommands: [
            AlertAcceptCommand.self,
            AlertDismissCommand.self,
            AlertTextCommand.self,
            AlertCheckCommand.self,
            AlertButtonsCommand.self,
        ],
        defaultSubcommand: AlertAcceptCommand.self
    )
}

private func requireDeviceWDA(globals: GlobalOptions, command: String) throws -> DeviceWDA {
    let store = SessionStore()
    let session = store.load()
    guard session.isDeviceMode, let udid = session.deviceUDID else {
        Output.printError(code: "NOT_DEVICE_MODE",
                        message: "\(command) requires device mode — connect with: agent-swift connect --device",
                        hint: "Run: agent-swift connect --device", useJson: globals.useJson)
        throw ExitCode(2)
    }
    return DeviceWDA(udid: udid)
}

struct AlertAcceptCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "accept", abstract: "Accept/allow the current alert")

    @OptionGroup var globals: GlobalOptions

    struct AlertAcceptResult: Codable {
        let accepted: Bool
    }

    func run() throws {
        let wda = try requireDeviceWDA(globals: globals, command: "alert accept")

        if globals.dryRun {
            if globals.useJson { print(Output.json(AlertAcceptResult(accepted: false))) }
            else { print("[dry-run] Would accept alert") }
            return
        }

        do {
            try wda.acceptAlert()
            let result = AlertAcceptResult(accepted: true)
            if globals.useJson { print(Output.json(result)) }
            else { print("Alert accepted") }
        } catch let err as WDAError {
            Output.printError(code: err.code, message: err.description,
                            hint: err.hint, useJson: globals.useJson)
            throw ExitCode(2)
        }
    }
}

struct AlertDismissCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "dismiss", abstract: "Dismiss/cancel the current alert")

    @OptionGroup var globals: GlobalOptions

    struct AlertDismissResult: Codable {
        let dismissed: Bool
    }

    func run() throws {
        let wda = try requireDeviceWDA(globals: globals, command: "alert dismiss")

        if globals.dryRun {
            if globals.useJson { print(Output.json(AlertDismissResult(dismissed: false))) }
            else { print("[dry-run] Would dismiss alert") }
            return
        }

        do {
            try wda.dismissAlert()
            let result = AlertDismissResult(dismissed: true)
            if globals.useJson { print(Output.json(result)) }
            else { print("Alert dismissed") }
        } catch let err as WDAError {
            Output.printError(code: err.code, message: err.description,
                            hint: err.hint, useJson: globals.useJson)
            throw ExitCode(2)
        }
    }
}

struct AlertTextCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "text", abstract: "Read the current alert message text")

    @OptionGroup var globals: GlobalOptions

    struct AlertTextResult: Codable {
        let text: String
    }

    func run() throws {
        let wda = try requireDeviceWDA(globals: globals, command: "alert text")

        if globals.dryRun {
            if globals.useJson { print(Output.json(AlertTextResult(text: ""))) }
            else { print("[dry-run] Would read alert text") }
            return
        }

        do {
            let text = try wda.getAlertText()
            let result = AlertTextResult(text: text)
            if globals.useJson { print(Output.json(result)) }
            else { print(text) }
        } catch let err as WDAError {
            Output.printError(code: err.code, message: err.description,
                            hint: err.hint, useJson: globals.useJson)
            throw ExitCode(2)
        }
    }
}

struct AlertCheckCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "check", abstract: "Check if an alert is present (exit 0 = yes, exit 1 = no)")

    @OptionGroup var globals: GlobalOptions

    struct AlertCheckResult: Codable {
        let alertPresent: Bool
    }

    func run() throws {
        let wda = try requireDeviceWDA(globals: globals, command: "alert check")

        if globals.dryRun {
            if globals.useJson { print(Output.json(AlertCheckResult(alertPresent: false))) }
            else { print("[dry-run] Would check alert presence") }
            return
        }

        let present = wda.isAlertPresent()
        let result = AlertCheckResult(alertPresent: present)
        if globals.useJson { print(Output.json(result)) }
        else { print(present ? "Alert is present" : "No alert present") }
        if !present { throw ExitCode(1) }
    }
}

struct AlertButtonsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "buttons", abstract: "List the current alert's button labels")

    @OptionGroup var globals: GlobalOptions

    struct AlertButtonsResult: Codable {
        let buttons: [String]
    }

    func run() throws {
        let wda = try requireDeviceWDA(globals: globals, command: "alert buttons")

        if globals.dryRun {
            if globals.useJson { print(Output.json(AlertButtonsResult(buttons: []))) }
            else { print("[dry-run] Would list alert buttons") }
            return
        }

        do {
            let buttons = try wda.getAlertButtons()
            let result = AlertButtonsResult(buttons: buttons)
            if globals.useJson { print(Output.json(result)) }
            else {
                if buttons.isEmpty { print("No buttons found") }
                else { buttons.forEach { print($0) } }
            }
        } catch let err as WDAError {
            Output.printError(code: err.code, message: err.description,
                            hint: err.hint, useJson: globals.useJson)
            throw ExitCode(2)
        }
    }
}

// MARK: - Permission

struct PermissionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "permission",
        abstract: "Handle iOS permission dialog chains — grant or deny",
        subcommands: [
            PermissionGrantCommand.self,
            PermissionDenyCommand.self,
            PermissionPreGrantCommand.self,
        ],
        defaultSubcommand: PermissionGrantCommand.self
    )
}

struct PermissionGrantCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "grant", abstract: "Accept current permission dialog + wait for and accept chained dialogs")

    @OptionGroup var globals: GlobalOptions

    @Option(name: .long, help: "Number of chained dialogs to accept (default 1)")
    var count: Int = 1

    @Option(name: .long, help: "Milliseconds to wait for next dialog in chain (default 2000)")
    var timeout: Int = 2000

    struct PermissionGrantResult: Codable {
        let granted: Int
        let total: Int
        let dialogs: [String]
    }

    func run() throws {
        let wda = try requireDeviceWDA(globals: globals, command: "permission grant")

        if globals.dryRun {
            let result = PermissionGrantResult(granted: 0, total: count, dialogs: [])
            if globals.useJson { print(Output.json(result)) }
            else { print("[dry-run] Would grant up to \(count) permission dialog(s)") }
            return
        }

        var granted = 0
        var dialogTexts: [String] = []

        for i in 0..<count {
            if i > 0 {
                let waitMs = timeout
                let deadline = Date().addingTimeInterval(Double(waitMs) / 1000.0)
                var found = false
                while Date() < deadline {
                    if wda.isAlertPresent() { found = true; break }
                    Thread.sleep(forTimeInterval: 0.3)
                }
                if !found { break }
            }

            do {
                let text = (try? wda.getAlertText()) ?? ""
                try wda.acceptAlert()
                granted += 1
                dialogTexts.append(text)
            } catch {
                if i == 0 {
                    Output.printError(code: "NO_ALERT", message: "No permission dialog found",
                                    hint: "Ensure the app has triggered a permission request", useJson: globals.useJson)
                    throw ExitCode(2)
                }
                break
            }
        }

        let result = PermissionGrantResult(granted: granted, total: count, dialogs: dialogTexts)
        if globals.useJson { print(Output.json(result)) }
        else { print("Granted \(granted)/\(count) permission dialog(s)") }
    }
}

struct PermissionDenyCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "deny", abstract: "Deny/reject the current permission dialog")

    @OptionGroup var globals: GlobalOptions

    struct PermissionDenyResult: Codable {
        let denied: Bool
    }

    func run() throws {
        let wda = try requireDeviceWDA(globals: globals, command: "permission deny")

        if globals.dryRun {
            if globals.useJson { print(Output.json(PermissionDenyResult(denied: false))) }
            else { print("[dry-run] Would deny permission dialog") }
            return
        }

        do {
            try wda.dismissAlert()
            let result = PermissionDenyResult(denied: true)
            if globals.useJson { print(Output.json(result)) }
            else { print("Permission denied") }
        } catch let err as WDAError {
            Output.printError(code: err.code, message: err.description,
                            hint: err.hint, useJson: globals.useJson)
            throw ExitCode(2)
        }
    }
}

// MARK: - Permission Pre-Grant

struct PermissionPreGrantCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pre-grant",
        abstract: "Build, install, and run a stub app to pre-grant all iOS permissions for a bundle ID"
    )

    @OptionGroup var globals: GlobalOptions

    @Option(name: .long, help: "Target bundle ID to pre-grant permissions for")
    var bundleId: String

    @Option(name: .long, help: "Device UDID (auto-detected if one device connected)")
    var udid: String?

    @Option(name: .long, help: "Apple Development Team ID for code signing")
    var teamId: String = "P83NR487HZ"

    @Option(name: .long, help: "Max seconds to wait for each permission dialog (default 5)")
    var dialogTimeout: Int = 5

    @Flag(name: .long, help: "Keep the stub app installed after granting (default: remove it)")
    var keep = false

    struct PreGrantResult: Codable {
        let bundleId: String
        let granted: Int
        let dialogs: [String]
        let steps: [StepResult]
    }

    struct StepResult: Codable {
        let step: String
        let success: Bool
        var message: String? = nil
    }

    func run() throws {
        var steps: [StepResult] = []

        // Step 1: Resolve device UDID
        let deviceUdid: String
        if let u = udid {
            deviceUdid = u
        } else {
            let (out, ec) = shell("pymobiledevice3 usbmux list --usb --no-color -o json 2>/dev/null")
            guard ec == 0, let data = out.data(using: .utf8),
                  let devices = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                  let first = devices.first, let u = first["UniqueDeviceID"] as? String ?? first["SerialNumber"] as? String else {
                Output.printError(code: "NO_DEVICE", message: "No iOS device found",
                                hint: "Connect a device via USB or pass --udid", useJson: globals.useJson)
                throw ExitCode(2)
            }
            deviceUdid = u
        }
        steps.append(StepResult(step: "detect_device", success: true, message: deviceUdid))
        if !globals.useJson { print("Device: \(deviceUdid)") }

        // Step 2: Generate Xcode project
        let tmpDir = "/tmp/PermissionGranter-\(ProcessInfo.processInfo.processIdentifier)"
        let srcDir = tmpDir
        let projDir = "\(tmpDir)/PermissionGranter.xcodeproj"

        try FileManager.default.createDirectory(atPath: projDir, withIntermediateDirectories: true)
        try PermissionGranterTemplate.swiftSource().write(toFile: "\(srcDir)/PermissionGranterApp.swift", atomically: true, encoding: .utf8)
        try PermissionGranterTemplate.infoPlist(bundleId: bundleId).write(toFile: "\(srcDir)/Info.plist", atomically: true, encoding: .utf8)
        try PermissionGranterTemplate.pbxproj().write(toFile: "\(projDir)/project.pbxproj", atomically: true, encoding: .utf8)

        steps.append(StepResult(step: "generate_project", success: true, message: srcDir))
        if !globals.useJson { print("Generated project at \(srcDir)") }

        // Step 3: Build
        if !globals.useJson { print("Building stub app...") }
        let buildCmd = """
        cd \(srcDir) && xcodebuild \
          -scheme PermissionGranter \
          -destination 'generic/platform=iOS' \
          -configuration Release \
          CODE_SIGN_STYLE=Automatic \
          DEVELOPMENT_TEAM=\(teamId) \
          PRODUCT_BUNDLE_IDENTIFIER=\(bundleId) \
          build 2>&1
        """
        let (buildOut, buildEc) = shell(buildCmd)
        guard buildEc == 0 else {
            let lastLines = buildOut.split(separator: "\n").suffix(10).joined(separator: "\n")
            steps.append(StepResult(step: "build", success: false, message: lastLines))
            Output.printError(code: "BUILD_FAILED", message: "xcodebuild failed",
                            hint: lastLines, useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Find the .app
        let (appPath, _) = shell("find ~/Library/Developer/Xcode/DerivedData -path '*/Release-iphoneos/PermissionGranter.app' -newer \(srcDir)/Info.plist 2>/dev/null | head -1")
        let app = appPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !app.isEmpty else {
            steps.append(StepResult(step: "build", success: false, message: "Cannot find built .app"))
            Output.printError(code: "BUILD_FAILED", message: "Built .app not found",
                            hint: "Check xcodebuild output", useJson: globals.useJson)
            throw ExitCode(2)
        }
        steps.append(StepResult(step: "build", success: true, message: app))
        if !globals.useJson { print("Built: \(app)") }

        // Step 4: Install
        if !globals.useJson { print("Installing on device...") }
        let (installOut, installEc) = shell("xcrun devicectl device install app --device \(deviceUdid) '\(app)' 2>&1")
        guard installEc == 0 else {
            steps.append(StepResult(step: "install", success: false, message: installOut.suffix(200).description))
            Output.printError(code: "INSTALL_FAILED", message: "devicectl install failed",
                            hint: String(installOut.suffix(200)), useJson: globals.useJson)
            throw ExitCode(2)
        }
        steps.append(StepResult(step: "install", success: true))
        if !globals.useJson { print("Installed \(bundleId)") }

        // Step 5: Launch (auto-requests permissions on startup)
        if !globals.useJson { print("Launching stub app...") }
        let (_, launchEc) = shell("pymobiledevice3 developer core-device launch-application --udid \(deviceUdid) \(bundleId) 2>&1")
        if launchEc != 0 {
            let (_, launchEc2) = shell("xcrun devicectl device process launch --device \(deviceUdid) \(bundleId) 2>&1")
            guard launchEc2 == 0 else {
                steps.append(StepResult(step: "launch", success: false))
                Output.printError(code: "LAUNCH_FAILED", message: "Cannot launch stub app",
                                hint: "Try manually: pymobiledevice3 developer core-device launch-application \(bundleId)", useJson: globals.useJson)
                throw ExitCode(2)
            }
        }
        steps.append(StepResult(step: "launch", success: true))
        if !globals.useJson { print("Launched \(bundleId)") }

        // Step 6: Accept permission dialogs via DTX
        if !globals.useJson { print("Accepting permission dialogs...") }
        Thread.sleep(forTimeInterval: 2.0)

        var granted = 0
        var dialogTexts: [String] = []
        let maxDialogs = 10

        for i in 0..<maxDialogs {
            if i > 0 { Thread.sleep(forTimeInterval: 1.0) }

            // Try DTX accessibility to find and press Allow buttons
            let (pressOut, pressEc) = shell("""
            pymobiledevice3 developer dtx accessibility list-items --udid \(deviceUdid) 2>/dev/null | \
            python3 -c "
import sys, json
items = json.load(sys.stdin)
for item in items:
    label = item.get('caption', '')
    if 'Allow' in label and 'Don' not in label:
        print(item.get('estimated_uid', ''))
        break
" 2>/dev/null
""")

            let uid = pressOut.trimmingCharacters(in: .whitespacesAndNewlines)
            if !uid.isEmpty && pressEc == 0 {
                let (_, tapEc) = shell("pymobiledevice3 developer dtx accessibility perform-press --element-uid '\(uid)' --udid \(deviceUdid) 2>/dev/null")
                if tapEc == 0 {
                    granted += 1
                    dialogTexts.append("Dialog \(i+1): accepted")
                    if !globals.useJson { print("  Accepted dialog \(i+1)") }
                    continue
                }
            }

            // Wait and retry once
            Thread.sleep(forTimeInterval: Double(dialogTimeout))
            let (pressOut2, pressEc2) = shell("""
            pymobiledevice3 developer dtx accessibility list-items --udid \(deviceUdid) 2>/dev/null | \
            python3 -c "
import sys, json
items = json.load(sys.stdin)
for item in items:
    label = item.get('caption', '')
    if 'Allow' in label and 'Don' not in label:
        print(item.get('estimated_uid', ''))
        break
" 2>/dev/null
""")
            let uid2 = pressOut2.trimmingCharacters(in: .whitespacesAndNewlines)
            if !uid2.isEmpty && pressEc2 == 0 {
                let (_, tapEc2) = shell("pymobiledevice3 developer dtx accessibility perform-press --element-uid '\(uid2)' --udid \(deviceUdid) 2>/dev/null")
                if tapEc2 == 0 {
                    granted += 1
                    dialogTexts.append("Dialog \(i+1): accepted (retry)")
                    if !globals.useJson { print("  Accepted dialog \(i+1) (retry)") }
                    continue
                }
            }

            // No more dialogs
            break
        }

        steps.append(StepResult(step: "grant_dialogs", success: granted > 0, message: "\(granted) dialog(s) accepted"))
        if !globals.useJson { print("Granted \(granted) permission(s)") }

        // Step 7: Cleanup
        try? FileManager.default.removeItem(atPath: tmpDir)
        if !keep {
            let (_, _) = shell("pymobiledevice3 developer core-device process terminate --udid \(deviceUdid) \(bundleId) 2>/dev/null")
        }

        let result = PreGrantResult(bundleId: bundleId, granted: granted, dialogs: dialogTexts, steps: steps)
        if globals.useJson { print(Output.json(result)) }
        else { print("\nDone: \(granted) permission(s) pre-granted for \(bundleId)") }
    }

    private func shell(_ command: String) -> (String, Int32) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", command]
        process.standardOutput = pipe
        process.standardError = pipe
        try? process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (String(data: data, encoding: .utf8) ?? "", process.terminationStatus)
    }

}

// MARK: - WDA Auth

struct WdaAuthCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "wda-auth", abstract: "Authorize WDA by entering XCTest passcode")

    @OptionGroup var globals: GlobalOptions

    @Argument(help: "Device passcode (numeric)")
    var passcode: String

    struct WdaAuthResult: Codable {
        let success: Bool
        let message: String
    }

    mutating func run() throws {
        let store = SessionStore()
        let session = store.load()
        guard session.isConnected else {
            Output.printError(code: "NOT_CONNECTED", message: "No active session",
                            hint: "Run: agent-swift connect --device --udid <UDID>", useJson: globals.useJson)
            throw ExitCode(2)
        }
        guard session.isDeviceMode, let udid = session.deviceUDID else {
            Output.printError(code: "NOT_DEVICE_MODE", message: "wda-auth requires device mode",
                            hint: "Run: agent-swift connect --device --udid <UDID>", useJson: globals.useJson)
            throw ExitCode(2)
        }

        let bridge = DeviceBridge(udid: udid)

        // Step 1: Start WDA to trigger the passcode dialog
        if !globals.useJson {
            print("Starting WDA to trigger XCTest passcode dialog...")
        }

        // Launch WDA in background — it will trigger the passcode dialog
        let wdaProcess = Process()
        let pymd3 = DeviceBridge.findPymobiledevice3()
        guard let execPath = pymd3 else {
            Output.printError(code: "PYMD3_NOT_FOUND", message: "pymobiledevice3 not found",
                            hint: "Install: pip3 install pymobiledevice3", useJson: globals.useJson)
            throw ExitCode(2)
        }
        wdaProcess.executableURL = URL(fileURLWithPath: execPath)
        wdaProcess.arguments = ["developer", "wda", "list-items",
                               "--xctrunner", "com.facebook.WebDriverAgentRunner.xctrunner",
                               "--udid", udid]
        wdaProcess.standardOutput = Pipe()
        wdaProcess.standardError = Pipe()
        try wdaProcess.run()

        // Step 2: Wait for passcode dialog to appear
        Thread.sleep(forTimeInterval: 3)

        // Step 3: Enter passcode via HID keyboard
        if !globals.useJson {
            print("Entering passcode via HID keyboard...")
        }

        do {
            try bridge.enterPasscode(passcode)
        } catch {
            wdaProcess.terminate()
            Output.printError(code: "PASSCODE_ENTRY_FAILED", message: "Failed to enter passcode: \(error)",
                            hint: "Ensure device is connected and Developer Mode is enabled", useJson: globals.useJson)
            throw ExitCode(2)
        }

        // Step 4: Wait for WDA to initialize after passcode entry
        Thread.sleep(forTimeInterval: 3)
        wdaProcess.terminate()

        // Step 5: Save passcode to session for automatic use
        var updatedSession = session
        updatedSession.devicePasscode = passcode
        try store.save(updatedSession)

        if globals.useJson {
            print(Output.json(WdaAuthResult(success: true, message: "XCTest authorized. Passcode saved for automatic WDA use.")))
        } else {
            print("XCTest authorized. Passcode saved for automatic WDA use.")
        }
    }
}

struct SetupWdaCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "setup-wda",
        abstract: "Install WebDriverAgent on a physical iOS device (required for alert accept/dismiss on permission dialogs)"
    )

    @OptionGroup var globals: GlobalOptions

    @Option(name: .long, help: "Target device UDID")
    var udid: String?

    @Option(name: .long, help: "Xcode development team ID")
    var teamId: String = "P83NR487HZ"

    struct SetupWdaResult: Codable {
        let installed: Bool
        let udid: String
        let message: String
    }

    func run() throws {
        let resolvedUdid: String
        if let u = udid {
            resolvedUdid = u
        } else {
            let store = SessionStore()
            let session = store.load()
            if let u = session.deviceUDID {
                resolvedUdid = u
            } else if let devices = try? DeviceBridge.listDevices(), let first = devices.first {
                resolvedUdid = first.udid
            } else {
                Output.printError(code: "NO_DEVICE", message: "No device specified and none found",
                                hint: "Use --udid <UDID> or connect a device", useJson: globals.useJson)
                throw ExitCode(2)
            }
        }

        if globals.dryRun {
            if globals.useJson { print(Output.json(SetupWdaResult(installed: false, udid: resolvedUdid, message: "dry-run"))) }
            else { print("[dry-run] Would install WDA on \(resolvedUdid)") }
            return
        }

        if !globals.useJson { print("Cloning WebDriverAgent...") }
        let tmpDir = "/tmp/agent-swift-wda-\(ProcessInfo.processInfo.processIdentifier)"
        let (_, cloneCode) = DeviceBridge.shellRun("/usr/bin/env",
            ["git", "clone", "--depth", "1", "https://github.com/appium/WebDriverAgent.git", tmpDir], timeout: 60)
        guard cloneCode == 0 else {
            Output.printError(code: "WDA_CLONE_FAILED", message: "Failed to clone WebDriverAgent",
                            hint: "Check network and git access", useJson: globals.useJson)
            throw ExitCode(2)
        }

        if !globals.useJson { print("Unlocking keychain...") }
        _ = DeviceBridge.shellRun("/usr/bin/security",
            ["unlock-keychain", "-p", "abcxyz", "\(NSHomeDirectory())/Library/Keychains/login.keychain-db"], timeout: 10)

        if !globals.useJson { print("Building WDA for device \(resolvedUdid)...") }
        let derivedData = "\(tmpDir)/build"
        let (buildOut, buildCode) = DeviceBridge.shellRun("/usr/bin/env", [
            "xcrun", "xcodebuild", "build-for-testing",
            "-project", "\(tmpDir)/WebDriverAgent.xcodeproj",
            "-scheme", "WebDriverAgentRunner",
            "-destination", "id=\(resolvedUdid)",
            "-derivedDataPath", derivedData,
            "CODE_SIGN_STYLE=Automatic",
            "DEVELOPMENT_TEAM=\(teamId)",
            "-allowProvisioningUpdates"
        ], timeout: 300)
        guard buildCode == 0 else {
            Output.printError(code: "WDA_BUILD_FAILED", message: "WDA build failed",
                            hint: buildOut.suffix(200).description, useJson: globals.useJson)
            throw ExitCode(2)
        }

        if !globals.useJson { print("Installing WDA on device...") }
        let appPath = "\(derivedData)/Build/Products/Debug-iphoneos/WebDriverAgentRunner-Runner.app"
        let (installOut, installCode) = DeviceBridge.shellRun("/usr/bin/env", [
            "xcrun", "devicectl", "device", "install", "app",
            "--device", resolvedUdid, appPath
        ], timeout: 120)
        guard installCode == 0 else {
            Output.printError(code: "WDA_INSTALL_FAILED", message: "WDA install failed",
                            hint: installOut.suffix(200).description, useJson: globals.useJson)
            throw ExitCode(2)
        }

        try? FileManager.default.removeItem(atPath: tmpDir)

        let result = SetupWdaResult(installed: true, udid: resolvedUdid,
                                     message: "WebDriverAgent installed — alert accept/dismiss now works on permission dialogs")
        if globals.useJson { print(Output.json(result)) }
        else { print("✓ WDA installed on \(resolvedUdid). Use: agent-swift alert accept") }
    }
}

struct SchemaCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "schema", abstract: "Show command schema")

    @Argument(help: "Command name (omit for all)")
    var command: String?

    func run() throws {
        if let cmd = command {
            guard let schema = allSchemas().first(where: { $0.name == cmd }) else {
                Output.printError(code: "INVALID_ARGS", message: "Unknown command: \(cmd)",
                                hint: "Run: agent-swift schema", useJson: true)
                throw ExitCode(2)
            }
            print(Output.json(schema))
        } else {
            print(Output.json(allSchemas()))
        }
    }
}

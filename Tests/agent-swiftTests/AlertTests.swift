import XCTest
@testable import AgentSwiftLib

final class AlertTests: XCTestCase {

    // MARK: - WDAError

    func testWDAErrorNoAlertCode() {
        let err = WDAError.noAlert
        XCTAssertEqual(err.code, "WDA_NO_ALERT")
        XCTAssertNil(err.hint)
    }

    func testWDAErrorNotRunningCode() {
        let err = WDAError.notRunning
        XCTAssertEqual(err.code, "WDA_NOT_RUNNING")
        XCTAssertNotNil(err.hint)
    }

    func testWDAErrorRequestFailedCode() {
        let err = WDAError.requestFailed("test")
        XCTAssertEqual(err.code, "WDA_REQUEST_FAILED")
        XCTAssertNotNil(err.hint)
    }

    func testWDAErrorCommandFailedCode() {
        let err = WDAError.commandFailed("fail msg")
        XCTAssertEqual(err.code, "WDA_COMMAND_FAILED")
        XCTAssertEqual(err.hint, "fail msg")
    }

    func testWDAErrorDescriptions() {
        XCTAssertTrue(WDAError.notRunning.description.contains("not running"))
        XCTAssertTrue(WDAError.noAlert.description.contains("No alert"))
        XCTAssertTrue(WDAError.requestFailed("x").description.contains("x"))
        XCTAssertTrue(WDAError.commandFailed("y").description.contains("y"))
    }

    // MARK: - DeviceWDA init

    func testDeviceWDAInit() {
        let wda = DeviceWDA(udid: "00008030-TEST")
        XCTAssertEqual(wda.udid, "00008030-TEST")
    }

    func testDeviceWDAInitWithDifferentUDID() {
        let wda = DeviceWDA(udid: "ABCD1234")
        XCTAssertEqual(wda.udid, "ABCD1234")
    }

    // MARK: - Alert result serialization

    func testAlertAcceptResultCodable() throws {
        struct AlertAcceptResult: Codable { let accepted: Bool }
        let result = AlertAcceptResult(accepted: true)
        let data = try JSONEncoder().encode(result)
        let decoded = try JSONDecoder().decode(AlertAcceptResult.self, from: data)
        XCTAssertTrue(decoded.accepted)
    }

    func testAlertDismissResultCodable() throws {
        struct AlertDismissResult: Codable { let dismissed: Bool }
        let result = AlertDismissResult(dismissed: true)
        let data = try JSONEncoder().encode(result)
        let decoded = try JSONDecoder().decode(AlertDismissResult.self, from: data)
        XCTAssertTrue(decoded.dismissed)
    }

    func testAlertTextResultCodable() throws {
        struct AlertTextResult: Codable { let text: String }
        let result = AlertTextResult(text: "\"OmiGlass\" Would Like to Use Bluetooth")
        let data = try JSONEncoder().encode(result)
        let decoded = try JSONDecoder().decode(AlertTextResult.self, from: data)
        XCTAssertEqual(decoded.text, "\"OmiGlass\" Would Like to Use Bluetooth")
    }

    func testAlertCheckResultCodable() throws {
        struct AlertCheckResult: Codable { let alertPresent: Bool }
        let resultTrue = AlertCheckResult(alertPresent: true)
        let dataTrue = try JSONEncoder().encode(resultTrue)
        let decodedTrue = try JSONDecoder().decode(AlertCheckResult.self, from: dataTrue)
        XCTAssertTrue(decodedTrue.alertPresent)

        let resultFalse = AlertCheckResult(alertPresent: false)
        let dataFalse = try JSONEncoder().encode(resultFalse)
        let decodedFalse = try JSONDecoder().decode(AlertCheckResult.self, from: dataFalse)
        XCTAssertFalse(decodedFalse.alertPresent)
    }

    func testAlertButtonsResultCodable() throws {
        struct AlertButtonsResult: Codable { let buttons: [String] }
        let result = AlertButtonsResult(buttons: ["Allow", "Don't Allow"])
        let data = try JSONEncoder().encode(result)
        let decoded = try JSONDecoder().decode(AlertButtonsResult.self, from: data)
        XCTAssertEqual(decoded.buttons.count, 2)
        XCTAssertEqual(decoded.buttons[0], "Allow")
        XCTAssertEqual(decoded.buttons[1], "Don't Allow")
    }

    func testAlertButtonsResultEmpty() throws {
        struct AlertButtonsResult: Codable { let buttons: [String] }
        let result = AlertButtonsResult(buttons: [])
        let data = try JSONEncoder().encode(result)
        let decoded = try JSONDecoder().decode(AlertButtonsResult.self, from: data)
        XCTAssertTrue(decoded.buttons.isEmpty)
    }

    // MARK: - Permission result serialization

    func testPermissionGrantResultCodable() throws {
        struct PermissionGrantResult: Codable {
            let granted: Int
            let total: Int
            let dialogs: [String]
        }
        let result = PermissionGrantResult(granted: 2, total: 3, dialogs: ["Bluetooth", "Local Network"])
        let data = try JSONEncoder().encode(result)
        let decoded = try JSONDecoder().decode(PermissionGrantResult.self, from: data)
        XCTAssertEqual(decoded.granted, 2)
        XCTAssertEqual(decoded.total, 3)
        XCTAssertEqual(decoded.dialogs.count, 2)
        XCTAssertEqual(decoded.dialogs[0], "Bluetooth")
    }

    func testPermissionDenyResultCodable() throws {
        struct PermissionDenyResult: Codable { let denied: Bool }
        let result = PermissionDenyResult(denied: true)
        let data = try JSONEncoder().encode(result)
        let decoded = try JSONDecoder().decode(PermissionDenyResult.self, from: data)
        XCTAssertTrue(decoded.denied)
    }

    func testPermissionGrantResultZeroGranted() throws {
        struct PermissionGrantResult: Codable {
            let granted: Int
            let total: Int
            let dialogs: [String]
        }
        let result = PermissionGrantResult(granted: 0, total: 1, dialogs: [])
        let data = try JSONEncoder().encode(result)
        let decoded = try JSONDecoder().decode(PermissionGrantResult.self, from: data)
        XCTAssertEqual(decoded.granted, 0)
        XCTAssertTrue(decoded.dialogs.isEmpty)
    }

    func testPermissionGrantResultMultipleDialogs() throws {
        struct PermissionGrantResult: Codable {
            let granted: Int
            let total: Int
            let dialogs: [String]
        }
        let result = PermissionGrantResult(granted: 3, total: 3, dialogs: ["BT", "LAN", "Notify"])
        let data = try JSONEncoder().encode(result)
        let decoded = try JSONDecoder().decode(PermissionGrantResult.self, from: data)
        XCTAssertEqual(decoded.granted, 3)
        XCTAssertEqual(decoded.dialogs.count, 3)
    }
}

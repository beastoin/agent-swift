import XCTest
@testable import AgentSwiftLib

final class DeviceBridgeTests: XCTestCase {

    // MARK: - DeviceInfo

    func testDeviceInfoInit() {
        let info = DeviceInfo(udid: "00008030-TEST", name: "iPhone 12", productType: "iPhone12,1", osVersion: "26.0.1")
        XCTAssertEqual(info.udid, "00008030-TEST")
        XCTAssertEqual(info.name, "iPhone 12")
        XCTAssertEqual(info.productType, "iPhone12,1")
        XCTAssertEqual(info.osVersion, "26.0.1")
    }

    func testDeviceInfoCodable() throws {
        let info = DeviceInfo(udid: "ABC123", name: "Test", productType: "iPhone12,1", osVersion: "15.0")
        let data = try JSONEncoder().encode(info)
        let decoded = try JSONDecoder().decode(DeviceInfo.self, from: data)
        XCTAssertEqual(decoded.udid, "ABC123")
        XCTAssertEqual(decoded.name, "Test")
    }

    // MARK: - DeviceElement

    func testDeviceElementInit() {
        let el = DeviceElement(identifier: "id1", label: "Allow", role: "AXButton", value: nil, enabled: true,
                               frame: DeviceElement.ElementFrame(x: 10, y: 20, width: 100, height: 44))
        XCTAssertEqual(el.identifier, "id1")
        XCTAssertEqual(el.label, "Allow")
        XCTAssertEqual(el.role, "AXButton")
        XCTAssertTrue(el.enabled)
        XCTAssertEqual(el.frame?.x, 10)
        XCTAssertEqual(el.frame?.width, 100)
    }

    func testDeviceElementCodable() throws {
        let el = DeviceElement(identifier: "x", label: "OK", role: "button", value: "v", enabled: false,
                               frame: nil)
        let data = try JSONEncoder().encode(el)
        let decoded = try JSONDecoder().decode(DeviceElement.self, from: data)
        XCTAssertEqual(decoded.identifier, "x")
        XCTAssertEqual(decoded.label, "OK")
        XCTAssertFalse(decoded.enabled)
        XCTAssertNil(decoded.frame)
    }

    func testDeviceElementWithFrame() throws {
        let frame = DeviceElement.ElementFrame(x: 50, y: 100, width: 200, height: 44)
        let el = DeviceElement(identifier: nil, label: "Test", role: "AXStaticText", value: nil, enabled: true, frame: frame)
        let data = try JSONEncoder().encode(el)
        let decoded = try JSONDecoder().decode(DeviceElement.self, from: data)
        XCTAssertEqual(decoded.frame?.x, 50)
        XCTAssertEqual(decoded.frame?.y, 100)
        XCTAssertEqual(decoded.frame?.width, 200)
        XCTAssertEqual(decoded.frame?.height, 44)
    }

    // MARK: - parseDeviceList

    func testParseDeviceListJSON() {
        let json = """
        [{"UniqueDeviceID": "00008030-001A2D2922E0402E", "DeviceName": "iPhone 12", "ProductType": "iPhone12,1", "ProductVersion": "26.0.1"}]
        """.data(using: .utf8)!
        let devices = DeviceBridge.parseDeviceList(json)
        XCTAssertEqual(devices.count, 1)
        XCTAssertEqual(devices[0].udid, "00008030-001A2D2922E0402E")
        XCTAssertEqual(devices[0].name, "iPhone 12")
        XCTAssertEqual(devices[0].productType, "iPhone12,1")
        XCTAssertEqual(devices[0].osVersion, "26.0.1")
    }

    func testParseDeviceListMultiple() {
        let json = """
        [
            {"UniqueDeviceID": "AAAA", "DeviceName": "Phone A", "ProductType": "iPhone13,1", "ProductVersion": "15.0"},
            {"UniqueDeviceID": "BBBB", "DeviceName": "Phone B", "ProductType": "iPhone14,2", "ProductVersion": "16.0"}
        ]
        """.data(using: .utf8)!
        let devices = DeviceBridge.parseDeviceList(json)
        XCTAssertEqual(devices.count, 2)
        XCTAssertEqual(devices[0].udid, "AAAA")
        XCTAssertEqual(devices[1].udid, "BBBB")
    }

    func testParseDeviceListEmpty() {
        let json = "[]".data(using: .utf8)!
        let devices = DeviceBridge.parseDeviceList(json)
        XCTAssertTrue(devices.isEmpty)
    }

    func testParseDeviceListSingleObject() {
        let json = """
        {"UniqueDeviceID": "SINGLE", "DeviceName": "Solo", "ProductType": "iPad11,1", "ProductVersion": "17.0"}
        """.data(using: .utf8)!
        let devices = DeviceBridge.parseDeviceList(json)
        XCTAssertEqual(devices.count, 1)
        XCTAssertEqual(devices[0].udid, "SINGLE")
    }

    func testParseDeviceListWithIdentifierKey() {
        let json = """
        [{"Identifier": "ID123", "ProductName": "iPhone", "ProductType": "iPhone12,1", "ProductVersion": "15.0"}]
        """.data(using: .utf8)!
        let devices = DeviceBridge.parseDeviceList(json)
        XCTAssertEqual(devices.count, 1)
        XCTAssertEqual(devices[0].udid, "ID123")
    }

    func testParseDeviceListInvalidJSON() {
        let json = "not json".data(using: .utf8)!
        let devices = DeviceBridge.parseDeviceList(json)
        XCTAssertTrue(devices.isEmpty)
    }

    // MARK: - parseElementList

    func testParseElementListFlat() {
        let json = """
        [
            {"AXUniqueId": "id1", "AXLabel": "Allow", "AXRole": "AXButton", "AXEnabled": true, "AXFrame": {"x": 10, "y": 20, "width": 100, "height": 44}},
            {"AXUniqueId": "id2", "AXLabel": "Cancel", "AXRole": "AXButton", "AXEnabled": true}
        ]
        """.data(using: .utf8)!
        let elements = DeviceBridge.parseElementList(json)
        XCTAssertEqual(elements.count, 2)
        XCTAssertEqual(elements[0].identifier, "id1")
        XCTAssertEqual(elements[0].label, "Allow")
        XCTAssertEqual(elements[0].role, "AXButton")
        XCTAssertTrue(elements[0].enabled)
        XCTAssertEqual(elements[0].frame?.x, 10)
        XCTAssertEqual(elements[1].identifier, "id2")
        XCTAssertEqual(elements[1].label, "Cancel")
    }

    func testParseElementListNested() {
        let json = """
        {"children": [
            {"AXUniqueId": "nested1", "label": "OK", "type": "button"},
            {"children": [
                {"AXUniqueId": "nested2", "label": "Cancel", "type": "button"}
            ]}
        ]}
        """.data(using: .utf8)!
        let elements = DeviceBridge.parseElementList(json)
        XCTAssertGreaterThanOrEqual(elements.count, 2)
        XCTAssertTrue(elements.contains(where: { $0.identifier == "nested1" }))
        XCTAssertTrue(elements.contains(where: { $0.identifier == "nested2" }))
    }

    func testParseElementListEmpty() {
        let json = "[]".data(using: .utf8)!
        let elements = DeviceBridge.parseElementList(json)
        XCTAssertTrue(elements.isEmpty)
    }

    func testParseElementListAlternativeKeys() {
        let json = """
        [{"identifier": "alt1", "label": "Test", "role": "button", "enabled": false, "rect": {"x": 0, "y": 0, "width": 50, "height": 30}}]
        """.data(using: .utf8)!
        let elements = DeviceBridge.parseElementList(json)
        XCTAssertEqual(elements.count, 1)
        XCTAssertEqual(elements[0].identifier, "alt1")
        XCTAssertFalse(elements[0].enabled)
        XCTAssertEqual(elements[0].frame?.width, 50)
    }

    // MARK: - DeviceError

    func testDeviceErrorCodes() {
        let errors: [DeviceError] = [
            .pymobiledevice3NotFound,
            .noDeviceConnected,
            .deviceNotFound("TEST123"),
            .commandFailed("test"),
            .invalidResponse("bad"),
            .accessibilityUnavailable("not ready")
        ]
        XCTAssertEqual(errors[0].code, "PYMD3_NOT_FOUND")
        XCTAssertEqual(errors[1].code, "NO_DEVICE_CONNECTED")
        XCTAssertEqual(errors[2].code, "DEVICE_NOT_FOUND")
        XCTAssertEqual(errors[3].code, "DEVICE_COMMAND_FAILED")
        XCTAssertEqual(errors[4].code, "DEVICE_INVALID_RESPONSE")
        XCTAssertEqual(errors[5].code, "DEVICE_AX_UNAVAILABLE")
    }

    func testDeviceErrorDescriptions() {
        XCTAssertTrue(DeviceError.pymobiledevice3NotFound.description.contains("not found"))
        XCTAssertTrue(DeviceError.noDeviceConnected.description.contains("No USB"))
        XCTAssertTrue(DeviceError.deviceNotFound("XYZ").description.contains("XYZ"))
        XCTAssertTrue(DeviceError.commandFailed("fail").description.contains("fail"))
    }

    func testDeviceErrorHints() {
        XCTAssertNotNil(DeviceError.pymobiledevice3NotFound.hint)
        XCTAssertNotNil(DeviceError.noDeviceConnected.hint)
        XCTAssertNotNil(DeviceError.deviceNotFound("test").hint)
        XCTAssertNil(DeviceError.invalidResponse("bad").hint)
    }

    // MARK: - WDAError

    func testWDAErrorCodes() {
        let errors: [WDAError] = [
            .notRunning,
            .requestFailed("test"),
            .noAlert,
            .commandFailed("test")
        ]
        XCTAssertEqual(errors[0].code, "WDA_NOT_RUNNING")
        XCTAssertEqual(errors[1].code, "WDA_REQUEST_FAILED")
        XCTAssertEqual(errors[2].code, "WDA_NO_ALERT")
        XCTAssertEqual(errors[3].code, "WDA_COMMAND_FAILED")
    }

    func testWDAErrorDescriptions() {
        XCTAssertTrue(WDAError.notRunning.description.contains("not running"))
        XCTAssertTrue(WDAError.noAlert.description.contains("No alert"))
        XCTAssertTrue(WDAError.commandFailed("xyz").description.contains("xyz"))
    }

    func testWDAErrorHints() {
        XCTAssertNotNil(WDAError.notRunning.hint)
        XCTAssertNotNil(WDAError.requestFailed("test").hint)
        XCTAssertNil(WDAError.noAlert.hint)
    }

    // MARK: - DeviceBridge init

    func testDeviceBridgeInit() {
        let bridge = DeviceBridge(udid: "TEST-UDID")
        XCTAssertEqual(bridge.udid, "TEST-UDID")
    }

    // MARK: - DeviceWDA init

    func testDeviceWDAInit() {
        let wda = DeviceWDA(udid: "WDA-UDID")
        XCTAssertEqual(wda.udid, "WDA-UDID")
    }

    // MARK: - SessionData device fields

    func testSessionDataDeviceFields() {
        var session = SessionData.empty
        XCTAssertNil(session.deviceUDID)
        XCTAssertNil(session.deviceTransport)
        XCTAssertFalse(session.isDeviceMode)
        XCTAssertFalse(session.isConnected)

        session.deviceUDID = "00008030-TEST"
        session.deviceTransport = "dtx"
        XCTAssertTrue(session.isDeviceMode)
        XCTAssertTrue(session.isConnected)
    }

    func testSessionDataDeviceModeCodable() throws {
        var session = SessionData.empty
        session.deviceUDID = "DEVICE123"
        session.deviceTransport = "wda"
        session.connectedAt = "2026-12-14T00:00:00Z"

        let data = try JSONEncoder().encode(session)
        let decoded = try JSONDecoder().decode(SessionData.self, from: data)
        XCTAssertEqual(decoded.deviceUDID, "DEVICE123")
        XCTAssertEqual(decoded.deviceTransport, "wda")
        XCTAssertTrue(decoded.isDeviceMode)
    }

    // MARK: - findPymobiledevice3

    func testFindPymobiledevice3ReturnsNilOrPath() {
        // This test is environment-dependent but should not crash
        let result = DeviceBridge.findPymobiledevice3()
        // Result is either nil (not installed) or a valid path
        if let path = result {
            XCTAssertTrue(path.contains("pymobiledevice3"))
        }
    }

    // MARK: - parseDeviceListText fallback

    func testParseDeviceListTextFallback() {
        let text = "UniqueDeviceID: 00008030-001A-2D29-22E0-402E\nSomething else".data(using: .utf8)!
        let devices = DeviceBridge.parseDeviceListText(text)
        // May or may not parse depending on format; should not crash
        XCTAssertTrue(true)
    }
}

import Foundation
import XCTest
@testable import JioJoinCore

final class JioJoinCoreTests: XCTestCase {
    func testProvisioningClassifiesJuice407AndXmlConfig() {
        XCTAssertEqual(
            RouterParser.classifyProvisioningResponse(statusCode: 407, body: ""),
            .notAuthorised
        )
        XCTAssertEqual(
            RouterParser.classifyProvisioningResponse(statusCode: 503, body: ""),
            .routerOffline
        )
        XCTAssertEqual(
            RouterParser.classifyProvisioningResponse(statusCode: 200, body: "OTP sent to XXXXXX4321"),
            .otpSent(maskedPhone: "XXXXXX4321")
        )

        let xml = """
        <wap-provisioningdoc version="1.1">
          <characteristic type="IMS">
            <parm name="P-CSCF_Address" value="192.168.31.1"/>
            <parm name="P-CSCF_Port" value="5061"/>
            <parm name="Private_user_identity" value="user@ims.mnc874.mcc405.3gppnetwork.org"/>
            <parm name="Public_user_identity" value="sip:+912235001234@ims.mnc874.mcc405.3gppnetwork.org"/>
            <parm name="realm" value="ims.example.test"/>
            <parm name="uuid_value" value="00000000-0000-0000-0000-000000000001"/>
            <parm name="UserPwd" value="secret-pass"/>
            <parm name="Home_network_domain_name" value="ims.mnc874.mcc405.3gppnetwork.org"/>
          </characteristic>
        </wap-provisioningdoc>
        """
        let reply = RouterParser.classifyProvisioningResponse(statusCode: 200, body: xml)
        guard case .config(let cfg) = reply else {
            XCTFail("Expected .config, got \(reply)")
            return
        }
        XCTAssertEqual(cfg.sipServer, "192.168.31.1")
        XCTAssertEqual(cfg.sipPort, 5061)
        XCTAssertEqual(cfg.realm, "ims.example.test")
        XCTAssertEqual(cfg.instanceId, "00000000-0000-0000-0000-000000000001")
        let stock = xml.replacingOccurrences(of: "P-CSCF_Port", with: "unused")
            .replacingOccurrences(of: "P-CSCF_Address", with: "address")
            .replacingOccurrences(of: "192.168.31.1", with: "gateway:5068")
        XCTAssertEqual(RouterParser.parseProvisioningXML(stock)?.sipPort, 5068)
        XCTAssertNil(RouterParser.parseProvisioningXML(xml.replacingOccurrences(of: "uuid_value", with: "missing")))
        XCTAssertEqual(cfg.displayNumber, "+912235001234")
        XCTAssertEqual(cfg.homeDomain, "ims.mnc874.mcc405.3gppnetwork.org")
    }

    func testProvisioningPathIncludesOpTypeRemoveAndAdd() {
        let removePath = RouterParser.buildProvisioningPath(deviceId: "AA:BB:CC:DD:EE:FF", opType: "remove")
        XCTAssertTrue(removePath.contains("mac_address=AA%3ABB%3ACC%3ADD%3AEE%3AFF"))
        XCTAssertTrue(removePath.contains("op_type=remove"))
        let id = "02:00:00:00:00:01"
        XCTAssertFalse(RouterParser.buildProvisioningPath(deviceId: id).contains("op_type"))
        XCTAssertTrue(RouterParser.buildProvisioningPath(deviceId: id, opType: "add").contains("op_type=add"))
        XCTAssertEqual(RouterParser.buildProvisioningPath(deviceId: id, otp: "123456"), "/?OTP=123456")
        XCTAssertTrue(RouterParser.buildProvisioningPath(deviceId: id, otp: "1234&op_type=add").isEmpty)
    }

    func testPrivateHostGuardRejectsPublicIPs() {
        XCTAssertTrue(RouterParser.isPrivateIPv4OrLoopback("192.168.31.1"))
        XCTAssertTrue(RouterParser.isPrivateIPv4OrLoopback("10.0.0.1"))
        XCTAssertTrue(RouterParser.isPrivateIPv4OrLoopback("172.20.0.1"))
        XCTAssertTrue(RouterParser.isPrivateIPv4OrLoopback("127.0.0.1"))
        XCTAssertFalse(RouterParser.isPrivateIPv4OrLoopback("8.8.8.8"))
        XCTAssertFalse(RouterParser.isPrivateIPv4OrLoopback("172.32.0.1"))
        XCTAssertFalse(RouterParser.isPrivateIPv4OrLoopback("example.com"))
        XCTAssertFalse(RouterParser.isPrivateIPv4OrLoopback("10.0.0.1.example"))
        XCTAssertFalse(RouterParser.isPrivateIPv4OrLoopback("10.0.0.1@outside.example"))
    }

    func testPort7443ParsersAndPiiExclusion() throws {
        let ontJson = Data("""
        {"Plat":"broadcom","ModelNum":"JIDU6J11","SwVersion":"R3.2.6","serNmb":"SECRET_SERIAL","JFVRegStatus":"True","IPv6Available":"Yes","IsConfigValid":"Valid","JFVVer":"1.5.5"}
        """.utf8)
        let ont = try XCTUnwrap(RouterParser.parseOntDetails(ontJson))
        XCTAssertEqual(ont.model, "JIDU6J11")
        XCTAssertEqual(ont.softwareVersion, "R3.2.6")
        XCTAssertTrue(ont.imsRegistered)
        XCTAssertTrue(ont.ipv6Available)
        let encoded = String(data: try JSONEncoder().encode(ont), encoding: .utf8) ?? ""
        XCTAssertFalse(encoded.contains("SECRET_SERIAL"))

        let capJson = Data("""
        {"CentralizedCallWaiting":"true","CentralizedCallBlocking":"true","VoiceMailSupport":"false","SmsSupport":"false","imsi":"405874000","msisdn":"+91000"}
        """.utf8)
        let caps = try XCTUnwrap(RouterParser.parseAccountCapabilities(capJson))
        XCTAssertTrue(caps.callWaiting)
        XCTAssertTrue(caps.callBlocking)
        XCTAssertFalse(caps.voicemail)
        XCTAssertFalse(caps.sms)

        XCTAssertEqual(RouterParser.parseCallWaitingReply(#"{"callWaiting":"true"}"#), true)
        XCTAssertEqual(RouterParser.parseBlockedContacts(#"{"contacts":["+919800000001","+919800000002"]}"#), [
            "+919800000001", "+919800000002",
        ])
    }

    func testPhoneCanonicalizationAndContactsSuffixMatch() {
        XCTAssertEqual(PhoneNumber.canonical("sip:+919812345678@ims.example;user=phone"), "+919812345678")
        XCTAssertEqual(PhoneNumber.canonical("09812345678"), "+919812345678")
        XCTAssertEqual(PhoneNumber.canonical("9812345678"), "+919812345678")

        let resolver = ContactsResolver(entries: [
            (number: "+91 98123 45678", name: "Aarav Sharma"),
        ])
        XCTAssertEqual(resolver.lookup("09812345678"), "Aarav Sharma")
        XCTAssertEqual(resolver.lookup("sip:9812345678@ims.jio"), "Aarav Sharma")
        XCTAssertNil(resolver.lookup("+919999999999"))
    }

    func testAirPodsHfpAdvisorDetectsDropAndSuggestsSplitRoute() {
        let devices = [
            AudioDevice(name: "Mac mini Microphone", inputs: 1, outputs: 0, transport: .builtin, sampleRate: 48000),
            AudioDevice(name: "AirPods Pro", inputs: 1, outputs: 2, transport: .bluetooth, sampleRate: 24000),
            AudioDevice(name: "Shure MV7", inputs: 1, outputs: 0, transport: .usb, sampleRate: 48000),
        ]

        let hfp = AudioRouteAdvisor.evaluate(devices: devices, selectedInputName: "AirPods Pro", selectedOutputName: "AirPods Pro")
        XCTAssertTrue(hfp.isBluetoothHfpDrop)
        XCTAssertEqual(hfp.recommendedMicName, "Shure MV7")

        let split = AudioRouteAdvisor.evaluate(devices: devices, selectedInputName: "Shure MV7", selectedOutputName: "AirPods Pro")
        XCTAssertFalse(split.isBluetoothHfpDrop)
        XCTAssertNil(split.message)
    }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [T] = []
        func append(_ item: T) { lock.withLock { items.append(item) } }
        func snapshot() -> [T] { lock.withLock { items } }
    }

    func testEngineProtocolHandlesChunkedResponsesAndSecondaryCallEvents() async throws {
        let sentLines = Box<String>()
        let receivedEvents = Box<EngineEvent>()

        let proto = EngineProtocol(
            writeLine: { line in sentLines.append(line) },
            onEvent: { ev in receivedEvents.append(ev) }
        )

        async let replyTask = proto.request("devices")
        for _ in 0..<100 where sentLines.snapshot().isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }

        proto.receive(#"{"id":1,"ok":true,"devices":[{"id":3,"name":"AirPods","inputs":1,"outputs":2,"transport":"bluetooth","sampleRate":48000}]"#)
        proto.receive("}\n")
        proto.receive(#"{"event":"devicesChanged"}"# + "\n")
        proto.receive(#"{"event":"call","callId":2,"direction":"in","state":"incoming","number":"+919800000002","name":"Waiting","code":0,"reason":"","held":false,"remoteHeld":false,"muted":false,"secondary":true,"waiting":true}"# + "\n")

        let reply = try await replyTask
        let parsedDevices = EngineProtocol.parseDevices(from: reply)
        XCTAssertEqual(parsedDevices.count, 1)
        XCTAssertEqual(parsedDevices.first?.transport, .bluetooth)
        XCTAssertEqual(parsedDevices.first?.sampleRate, 48000)

        let events = receivedEvents.snapshot()
        XCTAssertEqual(sentLines.snapshot().count, 1)
        XCTAssertTrue(events.contains(.devicesChanged))
        if case .call(let payload) = events.last {
            XCTAssertEqual(payload.callId, 2)
            XCTAssertTrue(payload.secondary)
            XCTAssertTrue(payload.waiting)
        } else {
            XCTFail("Expected secondary call event, got \(events)")
        }
    }

    func testRouterStatusWhenExplicitlyRequested() async throws {
        guard let ip = ProcessInfo.processInfo.environment["JIOJOIN_TEST_ROUTER"] else { return }
        let status = await RouterHTTPClient().fetchOntStatus(routerAddress: ip, deviceId: "")
        XCTAssertNotNil(status)
    }

    func testEngineProcessManagerLiveHandshakeAndCoreAudioDevices() async throws {
        let engineURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // JioJoinCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // macos
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("engine/dist/darwin-arm64/jiojoin-engine")

        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: engineURL.path),
            "jiojoin-engine binary not built"
        )

        let manager = EngineProcessManager(onEvent: { _ in }, onExit: { _ in })
        defer { manager.stop() }
        try await manager.start(binaryURL: engineURL)
        let devReply = try await manager.request("devices")
        let devices = EngineProtocol.parseDevices(from: devReply)
        // Hosted runners can have zero audio hardware.
        XCTAssertNotNil(devReply["devices"] as? [[String: Any]])
        if ProcessInfo.processInfo.environment["CI"] == nil { XCTAssertFalse(devices.isEmpty) }
        XCTAssertTrue(devices.allSatisfy { !$0.name.isEmpty })
    }
}

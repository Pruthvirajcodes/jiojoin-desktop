import CryptoKit
import Foundation
import Network
import Security

public enum RouterConstants {
    public static let hostname = "jiofiber.local.html"
    public static let provisioningPort = 8443
    public static let statusPort = 7443
    public static let bonjourServices = ["_iduap._tcp", "_wifiMeshAP._tcp"]
    public static let fallbackAddresses = ["192.168.29.1", "192.168.31.1"]
}

public enum RouterParser {
    public static func isPrivateIPv4OrLoopback(_ host: String) -> Bool {
        let parts = host.components(separatedBy: ".")
        guard parts.count == 4, parts.allSatisfy({ UInt8($0).map { String($0) } == $0 }),
              let a = Int(parts[0]), let b = Int(parts[1]) else { return false }
        if a == 10 || a == 127 { return true }
        if a == 172 && (16...31).contains(b) { return true }
        if a == 192 && b == 168 { return true }
        if a == 169 && b == 254 { return true }
        return false
    }

    public static func buildProvisioningPath(
        deviceId: String,
        otp: String? = nil,
        opType: String? = nil
    ) -> String {
        if let otp {
            guard otp.range(of: #"^[0-9]{4,8}$"#, options: .regularExpression) != nil else { return "" }
            return "/?OTP=\(otp)"
        }
        let escaped = deviceId.replacingOccurrences(of: ":", with: "%3A")
        let path = "/?terminal_sw_version=RCSAndrd&terminal_vendor=Desktop&terminal_model=Desktop&SMS_port=0&act_type=volatile&IMSI=&msisdn=&IMEI=&vers=0&token=&rcs_state=0&rcs_version=5.1B&rcs_profile=joyn_blackbird&client_vendor=JUIC&default_sms_app=2&default_vvm_app=0&device_type=vvm&client_version=JSEAndrd-1.0&mac_address=\(escaped)&alias=Desktop&nwk_intf=wifi"
        if let opType, opType == "add" || opType == "remove" { return path + "&op_type=\(opType)" }
        return path
    }

    public static func classifyProvisioningResponse(statusCode: Int, body: String) -> ProvisioningReply {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)

        // JUICE libims.so ConfigCurl*WhitelistHandler returns HTTP 407 for non-whitelisted devices.
        if statusCode == 407 {
            return .notAuthorised
        }
        if statusCode == 503 {
            return .routerOffline
        }
        if statusCode == 403 || statusCode == 401 {
            if trimmed.localizedCaseInsensitiveContains("otp") {
                return .invalidOtp
            }
            return .notAuthorised
        }
        if trimmed.isEmpty {
            return statusCode == 200 ? .notAuthorised : .unexpected(status: statusCode, detail: "Empty response")
        }

        let lower = trimmed.lowercased()
        if lower.contains("max") && lower.contains("limit") || lower.contains("device_limit") {
            return .deviceLimit
        }
        if lower.contains("invalid") && lower.contains("otp") {
            return .invalidOtp
        }
        if lower.contains("otp") && (lower.contains("sent") || lower.contains("generated") || lower.contains("success")) {
            let masked = extractMaskedPhone(from: trimmed)
            return .otpSent(maskedPhone: masked)
        }
        if lower.contains("wap-provisioningdoc") || lower.contains("<parm") {
            if let cfg = parseProvisioningXML(trimmed) {
                return .config(cfg)
            }
            return .notAuthorised
        }
        if statusCode == 200 {
            return .notAuthorised
        }
        return .unexpected(status: statusCode, detail: "HTTP \(statusCode)")
    }

    public static func parseProvisioningXML(_ xml: String) -> ProvisioningConfig? {
        let params = extractParmMap(xml)
        guard let realm = params["realm"], !realm.isEmpty,
              let instance = params["uuid_value"], instance.range(of: #"^[a-fA-F0-9-]{8,64}$"#, options: .regularExpression) != nil,
              let privateIdentity = params["username"] ?? params["private_user_identity"]?.replacingOccurrences(of: #"^sips?:"# , with: "", options: .regularExpression),
              let publicIdentity = params["public_user_identity"],
              publicIdentity.range(of: #"^sips?:[^@\s]+@[^@\s]+$"#, options: .regularExpression) != nil,
              let password = params["userpwd"], !privateIdentity.isEmpty, !password.isEmpty
        else { return nil }

        let homeDomain = params["home_network_domain_name"] ?? realm
        guard homeDomain.range(of: #"^[a-zA-Z0-9.-]+$"#, options: .regularExpression) != nil else { return nil }
        let address = params["address"] ?? params["p-cscf_address"] ?? params["proxy_address"] ?? ""
        let parts = address.split(separator: ":")
        let sipServer = parts.first.map(String.init) ?? ""
        let port = Int(params["p-cscf_port"] ?? params["proxy_port"] ?? (parts.count == 2 ? String(parts[1]) : "5068")) ?? 5068
        guard (1...65535).contains(port) else { return nil }
        let display = PhoneNumber.canonical(publicIdentity)
        let psap = (params["psoltid"] ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "+"))
        guard psap.allSatisfy({ $0.isNumber }) else { return nil }
        let pani = psap.isEmpty ? "GPON" : "GPON;PSAPId=+\(psap)"

        return ProvisioningConfig(
            sipServer: sipServer,
            sipPort: port,
            publicIdentity: publicIdentity,
            privateIdentity: privateIdentity,
            password: password,
            homeDomain: homeDomain,
            displayNumber: display,
            realm: realm,
            instanceId: instance,
            pani: pani
        )
    }

    private static func extractParmMap(_ xml: String) -> [String: String] {
        var result: [String: String] = [:]
        // Match <parm name="..." value="..."/> regardless of attribute order.
        let pattern = #"<parm\b([^>]*?)/?>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return result
        }
        let ns = xml as NSString
        for match in regex.matches(in: xml, range: NSRange(location: 0, length: ns.length)) {
            let attrs = ns.substring(with: match.range(at: 1))
            if let name = extractAttr("name", from: attrs),
               let value = extractAttr("value", from: attrs) {
                let key = name.lowercased()
                if result[key] == nil || result[key]?.isEmpty == true {
                    result[key] = unescapeXML(value)
                }
            }
        }
        return result
    }

    private static func extractAttr(_ name: String, from attrs: String) -> String? {
        let pattern = #"\b\#(name)\s*=\s*"([^"]*)""#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let ns = attrs as NSString
        guard let m = regex.firstMatch(in: attrs, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        return ns.substring(with: m.range(at: 1))
    }

    private static func unescapeXML(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
    }

    private static func extractMaskedPhone(from text: String) -> String? {
        let pattern = #"[xX*]{4,}\d{2,4}"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        return ns.substring(with: m.range)
    }

    // MARK: - Port 7443 JSON Parsers (strictly stripping PII like serNmb, imsi, msisdn, mac_address)

    public static func parseOntDetails(_ data: Data) -> OntDetails? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        func str(_ key: String) -> String {
            (obj[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let regStr = str("JFVRegStatus").lowercased()
        let ipv6Str = str("IPv6Available").lowercased()
        return OntDetails(
            model: str("ModelNum"),
            softwareVersion: str("SwVersion"),
            platform: str("Plat"),
            jfvVersion: str("JFVVer"),
            imsRegistered: regStr == "true" || regStr == "1" || regStr == "yes",
            ipv6Available: ipv6Str == "yes" || ipv6Str == "true" || ipv6Str == "1",
            configStatus: str("IsConfigValid")
        )
    }

    public static func parseSrvReachability(_ data: Data) -> RouterReachability? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let pcscf = obj["PcscfReachability"] as? String
        let ccs = obj["CCSReachability"] as? String
        if pcscf == nil && ccs == nil { return nil }
        return RouterReachability(pcscf: pcscf, ccs: ccs)
    }

    public static func parseAccountCapabilities(_ data: Data) -> RouterCapabilities? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        func flag(_ key: String) -> Bool {
            if let b = obj[key] as? Bool { return b }
            if let n = obj[key] as? NSNumber { return n.intValue != 0 }
            if let s = obj[key] as? String {
                let l = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return l == "true" || l == "1" || l == "yes" || l == "enabled"
            }
            return false
        }
        return RouterCapabilities(
            callWaiting: flag("CentralizedCallWaiting"),
            callBlocking: flag("CentralizedCallBlocking"),
            voicemail: flag("VoiceMailSupport"),
            sms: flag("SmsSupport"),
            selfHelpLogs: flag("SelfHelpONTLogs"),
            autoWhitelist: flag("JTCAutoWhitelist")
        )
    }

    public static func parseCallWaitingReply(_ text: String) -> Bool? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = trimmed.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            for key in ["callWaiting", "CallWaiting", "status", "Status", "enabled"] {
                if let b = obj[key] as? Bool { return b }
                if let s = obj[key] as? String {
                    let l = s.lowercased()
                    if l == "true" || l == "on" || l == "enabled" || l == "1" { return true }
                    if l == "false" || l == "off" || l == "disabled" || l == "0" { return false }
                }
            }
        }
        let lower = trimmed.lowercased()
        if lower == "true" || lower == "enabled" || lower == "on" { return true }
        if lower == "false" || lower == "disabled" || lower == "off" { return false }
        return nil
    }

    public static func parseBlockedContacts(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if let data = trimmed.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) {
            if let arr = json as? [String] {
                return arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            }
            if let obj = json as? [String: Any] {
                for key in ["contacts", "blockedContacts", "blockList", "list"] {
                    if let arr = obj[key] as? [String] {
                        return arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    }
                    if let csv = obj[key] as? String {
                        return csv.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    }
                }
            }
        }
        return []
    }
}

// MARK: - Strict Router TLS Pinning Delegate

private final class RouterPinningDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              RouterParser.isPrivateIPv4OrLoopback(challenge.protectionSpace.host)
        else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first
        else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        var commonName: CFString?
        SecCertificateCopyCommonName(leaf, &commonName)
        // SecKey exports the RSA public key as PKCS#1. Pin the same router
        // key used by the Blood client (whose curl uses SPKI encoding).
        if let cn = commonName as String?, cn.caseInsensitiveCompare(RouterConstants.hostname) == .orderedSame,
           let key = SecCertificateCopyKey(leaf),
           let bytes = SecKeyCopyExternalRepresentation(key, nil) as Data?,
           Data(SHA256.hash(data: bytes)).base64EncodedString() == "EwDoi1Bugs8DzskdaEd6+lChfMwJ9v3A5lNg32ltMys=" {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

public enum RouterClientError: Error, LocalizedError {
    case nonPrivateHost(String)
    case httpError(Int)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .nonPrivateHost(let h): return "Refused to connect to non-local router address \(h)."
        case .httpError(let c): return "Router returned HTTP \(c)."
        case .invalidResponse: return "Unexpected response from JioFiber router."
        }
    }
}

/// Native macOS HTTPS client for JioFiber ports 8443 (provisioning) and 7443 (ONT status/controls).
public final class RouterHTTPClient: @unchecked Sendable {
    private let session: URLSession
    private let delegate = RouterPinningDelegate()

    public init(timeout: TimeInterval = 5.0) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout * 2
        cfg.waitsForConnectivity = false
        cfg.connectionProxyDictionary = [:]
        self.session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }

    public func requestProvisioning(
        routerAddress: String,
        deviceId: String,
        otp: String? = nil,
        opType: String? = nil
    ) async throws -> ProvisioningReply {
        guard RouterParser.isPrivateIPv4OrLoopback(routerAddress) else {
            throw RouterClientError.nonPrivateHost(routerAddress)
        }
        let path = RouterParser.buildProvisioningPath(deviceId: deviceId, otp: otp, opType: opType)
        guard RouterParser.isPrivateIPv4OrLoopback(routerAddress), !path.isEmpty,
              let url = URL(string: "https://\(routerAddress):\(RouterConstants.provisioningPort)\(path)") else {
            throw RouterClientError.invalidResponse
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("\(RouterConstants.hostname):\(RouterConstants.provisioningPort)", forHTTPHeaderField: "Host")
        req.setValue("JioJoin/1.0", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw RouterClientError.invalidResponse
        }
        let body = String(data: data, encoding: .utf8) ?? ""
        if http.statusCode == 200, body.isEmpty, opType == "add", otp == nil,
           http.value(forHTTPHeaderField: "Set-Cookie") != nil {
            return .otpSent(maskedPhone: nil)
        }
        return RouterParser.classifyProvisioningResponse(statusCode: http.statusCode, body: body)
    }

    /// Sends only the OTP with the ephemeral session cookie, waits 1 s for WITS-based routers to flush `Whitelist.dat`, then fetches config.
    public func verifyOtpAndFetchConfig(
        routerAddress: String,
        deviceId: String,
        otp: String
    ) async throws -> ProvisioningReply {
        let first = try await requestProvisioning(
            routerAddress: routerAddress,
            deviceId: deviceId,
            otp: otp,
            opType: "add"
        )
        if case .config = first { return first }
        if case .invalidOtp = first { return first }
        if case .deviceLimit = first { return first }

        try await Task.sleep(nanoseconds: 1_000_000_000)
        return try await requestProvisioning(routerAddress: routerAddress, deviceId: deviceId)
    }

    /// Releases the router's whitelist slot (`op_type=remove`).
    public func dewhitelist(routerAddress: String, deviceId: String) async throws {
        _ = try await requestProvisioning(
            routerAddress: routerAddress,
            deviceId: deviceId,
            opType: "remove"
        )
    }

    public func fetchOntStatus(routerAddress: String, deviceId: String) async -> OntDetails? {
        guard RouterParser.isPrivateIPv4OrLoopback(routerAddress) else { return nil }
        async let ontData = fetch7443(routerAddress: routerAddress, path: "/getONTDetails", deviceId: deviceId)
        async let reachData = fetch7443(routerAddress: routerAddress, path: "/getSrvReachabilityDetails", deviceId: deviceId)
        async let capData = fetch7443(routerAddress: routerAddress, path: "/request_account", deviceId: deviceId)

        guard let ontRaw = await ontData, let base = RouterParser.parseOntDetails(ontRaw) else {
            return nil
        }
        let reach = (await reachData).flatMap { RouterParser.parseSrvReachability($0) }
        let caps = (await capData).flatMap { RouterParser.parseAccountCapabilities($0) }
        return OntDetails(
            model: base.model,
            softwareVersion: base.softwareVersion,
            platform: base.platform,
            jfvVersion: base.jfvVersion,
            imsRegistered: base.imsRegistered,
            ipv6Available: base.ipv6Available,
            configStatus: base.configStatus,
            reachability: reach,
            capabilities: caps
        )
    }

    public func getCallWaiting(routerAddress: String, deviceId: String) async throws -> Bool {
        guard let data = await fetch7443(routerAddress: routerAddress, path: "/callWaiting/?get", deviceId: deviceId),
              let text = String(data: data, encoding: .utf8),
              let enabled = RouterParser.parseCallWaitingReply(text)
        else {
            throw RouterClientError.invalidResponse
        }
        return enabled
    }

    public func setCallWaiting(routerAddress: String, deviceId: String, enabled: Bool) async throws -> Bool {
        let val = enabled ? "true" : "false"
        guard let data = await fetch7443(routerAddress: routerAddress, path: "/callWaiting/?set=\(val)", deviceId: deviceId),
              let text = String(data: data, encoding: .utf8)
        else {
            throw RouterClientError.invalidResponse
        }
        return RouterParser.parseCallWaitingReply(text) ?? enabled
    }

    public func listBlockedContacts(routerAddress: String, deviceId: String) async throws -> [String] {
        guard let data = await fetch7443(routerAddress: routerAddress, path: "/blockContact?operation=get", deviceId: deviceId),
              let text = String(data: data, encoding: .utf8)
        else {
            throw RouterClientError.invalidResponse
        }
        return RouterParser.parseBlockedContacts(text)
    }

    public func mutateBlockedContact(
        routerAddress: String,
        deviceId: String,
        number: String,
        add: Bool
    ) async throws {
        let op = add ? "add" : "del"
        let encoded = number.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? number
        guard await fetch7443(
            routerAddress: routerAddress,
            path: "/blockContact?operation=\(op)&contact=\(encoded)",
            deviceId: deviceId
        ) != nil else {
            throw RouterClientError.invalidResponse
        }
    }

    private func fetch7443(routerAddress: String, path: String, deviceId: String) async -> Data? {
        guard RouterParser.isPrivateIPv4OrLoopback(routerAddress), !path.isEmpty,
              let url = URL(string: "https://\(routerAddress):\(RouterConstants.statusPort)\(path)") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("\(RouterConstants.hostname):\(RouterConstants.statusPort)", forHTTPHeaderField: "Host")
        req.setValue(deviceId, forHTTPHeaderField: "X-MacAddress")
        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode)
        else {
            return nil
        }
        return data
    }
}

// MARK: - Native Bonjour + DNS + Fallback Router Discovery

public final class RouterDiscovery: @unchecked Sendable {
    private let client: RouterHTTPClient

    public init(client: RouterHTTPClient = RouterHTTPClient(timeout: 2.5)) {
        self.client = client
    }

    public func discover(overrideAddress: String? = nil, deviceId: String) async -> RouterInfo? {
        if let raw = overrideAddress?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           RouterParser.isPrivateIPv4OrLoopback(raw) {
            let ont = await client.fetchOntStatus(routerAddress: raw, deviceId: deviceId)
            return RouterInfo(address: raw, source: .override, ont: ont)
        }

        // 1. Native Bonjour browse (_iduap._tcp, _wifiMeshAP._tcp) — matches JUICE xe0/lk0.
        for ip in await browseBonjour(timeout: 1.2) {
            if let ont = await client.fetchOntStatus(routerAddress: ip, deviceId: deviceId) {
                return RouterInfo(address: ip, source: .bonjour, ont: ont)
            }
        }

        // 2. DNS jiofiber.local.html
        if let dnsIp = resolveDNS(RouterConstants.hostname),
           RouterParser.isPrivateIPv4OrLoopback(dnsIp) {
            if let ont = await client.fetchOntStatus(routerAddress: dnsIp, deviceId: deviceId) {
                return RouterInfo(address: dnsIp, source: .dns, ont: ont)
            }
        }

        // 3. Stock JioFiber router gateways
        for candidate in RouterConstants.fallbackAddresses {
            if let ont = await client.fetchOntStatus(routerAddress: candidate, deviceId: deviceId) {
                return RouterInfo(address: candidate, source: .fallback, ont: ont)
            }
        }
        return nil
    }

    private final class BonjourCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var browsers: [NWBrowser] = []
        private var endpoints: [NWEndpoint] = []
        private var finished = false

        func addBrowser(_ browser: NWBrowser) {
            lock.withLock { browsers.append(browser) }
        }

        func addEndpoints(_ found: [NWEndpoint]) {
            lock.withLock { endpoints.append(contentsOf: found) }
        }

        func finish() -> [String]? {
            let snapshot: ([NWBrowser], [NWEndpoint])? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                return (browsers, endpoints)
            }
            guard let (activeBrowsers, found) = snapshot else { return nil }
            activeBrowsers.forEach { $0.cancel() }
            var ips: [String] = []
            for ep in found {
                if case .hostPort(let host, _) = ep {
                    let s = "\(host)"
                    if RouterParser.isPrivateIPv4OrLoopback(s), !ips.contains(s) {
                        ips.append(s)
                    }
                }
            }
            return ips
        }
    }

    private func browseBonjour(timeout: TimeInterval) async -> [String] {
        await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "jiojoin.bonjour")
            let collector = BonjourCollector()

            for service in RouterConstants.bonjourServices {
                let browser = NWBrowser(for: .bonjour(type: service, domain: "local."), using: .tcp)
                browser.browseResultsChangedHandler = { results, _ in
                    collector.addEndpoints(results.map(\.endpoint))
                }
                browser.start(queue: queue)
                collector.addBrowser(browser)
            }

            queue.asyncAfter(deadline: .now() + timeout) {
                if let ips = collector.finish() {
                    continuation.resume(returning: ips)
                }
            }
        }
    }

    private func resolveDNS(_ host: String) -> String? {
        var hints = addrinfo(
            ai_flags: 0,
            ai_family: AF_INET,
            ai_socktype: SOCK_STREAM,
            ai_protocol: 0,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return nil }
        defer { freeaddrinfo(res) }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        if let sa = first.pointee.ai_addr {
            var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            if inet_ntop(AF_INET, &sin, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                return String(cString: buf)
            }
        }
        return nil
    }
}

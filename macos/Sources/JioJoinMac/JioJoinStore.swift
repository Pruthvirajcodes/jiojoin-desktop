import AppKit
import Foundation
import JioJoinCore
import ServiceManagement
import SwiftUI

@MainActor
public final class JioJoinStore: ObservableObject {
    @Published public var lineState: LineState = .disconnected
    @Published public var lineDetail: String = ""
    @Published public var router: RouterInfo?
    @Published public var config: ProvisioningConfig?
    @Published public var call: CallSession?
    @Published public var secondaryCall: CallSession?
    @Published public var devices: [AudioDevice] = []
    @Published public var selectedInputName: String = ""
    @Published public var selectedOutputName: String = ""
    @Published public var routeAdvice: AudioRouteAdvice = AudioRouteAdvice(
        isBluetoothHfpDrop: false,
        recommendedMicName: nil,
        message: nil
    )
    @Published public var history: [CallHistoryItem] = []
    @Published public var callWaitingEnabled: Bool?
    @Published public var blockedContacts: [String] = []
    @Published public var otpRequested: Bool = false
    @Published public var otpMaskedPhone: String?
    @Published public var otpError: String = ""
    @Published public var routerOverride: String = ""
    @Published public var launchAtLogin: Bool = false
    @Published public var notice: String = ""

    public let deviceId: String
    private let routerClient = RouterHTTPClient()
    private let discovery: RouterDiscovery
    private let contacts = ContactsResolver()
    private let netMonitor = NetworkMonitor()
    private let historyStore = HistoryStore()
    private var engine: EngineProcessManager?
    private var incomingHUD: IncomingCallHUDController?
    private var reconnectTask: Task<Void, Never>?

    public init() {
        self.deviceId = KeychainVault.loadOrCreateDeviceId()
        self.discovery = RouterDiscovery(client: routerClient)
        self.history = historyStore.load()
        self.launchAtLogin = SMAppService.mainApp.status == .enabled
        self.incomingHUD = IncomingCallHUDController(
            onAnswer: { [weak self] in Task { @MainActor in await self?.answer() } },
            onDecline: { [weak self] in Task { @MainActor in await self?.hangup() } }
        )
    }

    public func bootstrap() {
        Task {
            await contacts.refreshFromSystemContacts()
            await connect()
        }
        netMonitor.start { [weak self] satisfied, iface in
            Task { @MainActor in
                guard let self else { return }
                if satisfied && (self.lineState == .disconnected || self.lineState == .retrying || self.lineState == .error) {
                    self.lineDetail = "Network changed (\(iface)); reconnecting…"
                    await self.connect()
                }
            }
        }
    }

    public func connect() async {
        reconnectTask?.cancel()
        lineState = .discovering
        lineDetail = "Looking for your JioFiber router…"
        notice = ""

        guard let found = await discovery.discover(overrideAddress: routerOverride, deviceId: deviceId) else {
            lineState = .retrying
            lineDetail = "No JioFiber router found on this Wi-Fi."
            scheduleReconnect(delaySeconds: 8)
            return
        }
        router = found

        do {
            let reply = try await routerClient.requestProvisioning(
                routerAddress: found.address,
                deviceId: deviceId
            )
            switch reply {
            case .config(let cfg):
                config = cfg
                await startEngineAndRegister(cfg: cfg, routerAddress: found.address)
                await refreshRouterControls()
            case .notAuthorised:
                lineState = .needsPairing
                lineDetail = "Pair this Mac once with your JioFiber OTP."
            case .routerOffline:
                lineState = .retrying
                lineDetail = "Router voice service is offline."
                scheduleReconnect(delaySeconds: 15)
            case .deviceLimit:
                lineState = .error
                lineDetail = "Your router has reached its 6-device JioJoin limit."
            case .otpSent(let masked):
                otpRequested = true
                otpMaskedPhone = masked
                lineState = .needsPairing
            case .invalidOtp:
                lineState = .needsPairing
                otpError = "That OTP was rejected."
            case .unexpected(_, let detail):
                lineState = .retrying
                lineDetail = detail
                scheduleReconnect(delaySeconds: 10)
            }
        } catch {
            lineState = .retrying
            lineDetail = error.localizedDescription
            scheduleReconnect(delaySeconds: 10)
        }
    }

    public func requestOTP() async {
        guard let addr = router?.address else { return }
        otpError = ""
        do {
            let reply = try await routerClient.requestProvisioning(
                routerAddress: addr,
                deviceId: deviceId,
                opType: "add"
            )
            switch reply {
            case .otpSent(let masked):
                otpRequested = true
                otpMaskedPhone = masked
            case .config(let cfg):
                config = cfg
                await startEngineAndRegister(cfg: cfg, routerAddress: addr)
            case .deviceLimit:
                otpError = "Device limit reached on router. Sign out an unused device first."
            default:
                otpRequested = true
            }
        } catch {
            otpError = error.localizedDescription
        }
    }

    public func submitOTP(_ code: String) async {
        guard let addr = router?.address else { return }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        otpError = ""
        do {
            let reply = try await routerClient.verifyOtpAndFetchConfig(
                routerAddress: addr,
                deviceId: deviceId,
                otp: trimmed
            )
            switch reply {
            case .config(let cfg):
                otpRequested = false
                config = cfg
                await startEngineAndRegister(cfg: cfg, routerAddress: addr)
                await refreshRouterControls()
            case .invalidOtp:
                otpError = "Invalid OTP. Check the code and try again."
            case .deviceLimit:
                otpError = "Device limit reached on router."
            default:
                otpError = "Router did not return credentials yet. Try again."
            }
        } catch {
            otpError = error.localizedDescription
        }
    }

    public func signOut(releaseRouterSlot: Bool) async {
        reconnectTask?.cancel()
        _ = try? await engine?.request("unregister")
        engine?.stop()
        engine = nil
        if releaseRouterSlot, let addr = router?.address {
            try? await routerClient.dewhitelist(routerAddress: addr, deviceId: deviceId)
        }
        config = nil
        call = nil
        secondaryCall = nil
        lineState = .needsPairing
        lineDetail = releaseRouterSlot ? "Signed out and released router slot." : "Disconnected."
    }

    private func startEngineAndRegister(cfg: ProvisioningConfig, routerAddress: String) async {
        lineState = .connecting
        lineDetail = "Connecting voice line…"

        let mgr = EngineProcessManager(
            onEvent: { [weak self] ev in
                Task { @MainActor in self?.handleEngineEvent(ev) }
            },
            onExit: { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    if self.lineState == .registered || self.lineState == .connecting {
                        self.lineState = .retrying
                        self.lineDetail = "Calling engine restarted; reconnecting…"
                        self.scheduleReconnect(delaySeconds: 3)
                    }
                }
            }
        )

        do {
            try await mgr.start()
            self.engine = mgr
            await refreshDevices()
            _ = try await mgr.request("register", params: [
                "proxy": "sip:\(routerAddress):\(cfg.sipPort);transport=tls;lr",
                "registrar": "sip:\(cfg.homeDomain)",
                "identity": cfg.publicIdentity,
                "authUser": cfg.privateIdentity,
                "authRealm": cfg.homeDomain,
                "password": cfg.password,
                "instanceId": deviceId,
                "pani": cfg.pani,
                "tlsName": RouterConstants.hostname,
            ])
        } catch {
            lineState = .error
            lineDetail = error.localizedDescription
        }
    }

    private func scheduleReconnect(delaySeconds: UInt64) {
        reconnectTask?.cancel()
        reconnectTask = Task {
            try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await connect()
        }
    }

    // MARK: - Call Controls

    public func dial(_ raw: String) async {
        guard let cfg = config, lineState == .registered else {
            notice = "Line is not connected."
            return
        }
        switch PhoneNumber.toDialString(raw) {
        case .failure(let err):
            notice = err.localizedDescription
        case .success(let dialStr):
            notice = ""
            let canonical = PhoneNumber.canonical(dialStr)
            let resolvedName = contacts.lookup(canonical) ?? ""
            call = CallSession(
                direction: .outgoing,
                number: canonical,
                name: resolvedName,
                state: .dialing
            )
            do {
                let reply = try await engine?.request("dial", params: [
                    "uri": PhoneNumber.buildDialUri(dial: dialStr, homeDomain: cfg.homeDomain),
                    "number": dialStr,
                ])
                if let cid = reply?["callId"] as? Int {
                    call?.engineCallId = cid
                }
            } catch {
                notice = error.localizedDescription
                call = nil
            }
        }
    }

    public func answer() async {
        guard let cid = call?.engineCallId else { return }
        incomingHUD?.dismiss()
        _ = try? await engine?.request("answer", params: ["callId": cid])
    }

    public func hangup() async {
        incomingHUD?.dismiss()
        guard let cid = call?.engineCallId else {
            call = nil
            return
        }
        _ = try? await engine?.request("hangup", params: ["callId": cid])
    }

    public func toggleMute() async {
        guard let current = call else { return }
        let next = !current.muted
        _ = try? await engine?.request("mute", params: ["on": next])
        call?.muted = next
    }

    public func toggleHold() async {
        guard let current = call, let cid = current.engineCallId else { return }
        let next = !current.held
        _ = try? await engine?.request("hold", params: ["callId": cid, "on": next])
    }

    public func sendDtmf(_ digits: String) async {
        guard let cid = call?.engineCallId else { return }
        _ = try? await engine?.request("dtmf", params: ["callId": cid, "digits": digits])
    }

    public func answerSecondary() async {
        guard let waiting = secondaryCall, let cid = waiting.engineCallId else { return }
        do {
            _ = try await engine?.request("answer", params: ["callId": cid])
            let prev = call
            call = CallSession(
                id: waiting.id,
                engineCallId: cid,
                direction: waiting.direction,
                number: waiting.number,
                name: waiting.name,
                state: .connecting,
                startedAt: waiting.startedAt
            )
            if var p = prev {
                p.held = true
                secondaryCall = p
            } else {
                secondaryCall = nil
            }
        } catch {
            notice = error.localizedDescription
        }
    }

    public func declineSecondary() async {
        guard let cid = secondaryCall?.engineCallId else { return }
        _ = try? await engine?.request("hangup", params: ["callId": cid])
    }

    public func swapCalls() async {
        guard var primary = call, var sec = secondaryCall, sec.state != .incoming else { return }
        do {
            _ = try await engine?.request("swap")
            primary.held = true
            sec.held = false
            call = sec
            secondaryCall = primary
        } catch {
            notice = error.localizedDescription
        }
    }

    // MARK: - Audio & AirPods HFP Guard

    public func refreshDevices() async {
        guard let reply = try? await engine?.request("devices") else { return }
        devices = EngineProtocol.parseDevices(from: reply)
        if let inp = reply["input"] as? String { selectedInputName = inp }
        if let out = reply["output"] as? String { selectedOutputName = out }
        routeAdvice = AudioRouteAdvisor.evaluate(
            devices: devices,
            selectedInputName: selectedInputName.isEmpty ? nil : selectedInputName,
            selectedOutputName: selectedOutputName.isEmpty ? nil : selectedOutputName
        )
    }

    public func selectAudioDevices(inputName: String, outputName: String) async {
        selectedInputName = inputName
        selectedOutputName = outputName
        _ = try? await engine?.request("setDevices", params: [
            "input": inputName,
            "output": outputName,
        ])
        routeAdvice = AudioRouteAdvisor.evaluate(
            devices: devices,
            selectedInputName: selectedInputName.isEmpty ? nil : selectedInputName,
            selectedOutputName: selectedOutputName.isEmpty ? nil : selectedOutputName
        )
    }

    public func applySplitAirPodsRoute() async {
        guard let recMic = routeAdvice.recommendedMicName else { return }
        await selectAudioDevices(inputName: recMic, outputName: selectedOutputName)
    }

    // MARK: - Port 7443 Router Controls

    public func refreshRouterControls() async {
        guard let addr = router?.address, let caps = router?.ont?.capabilities else { return }
        if caps.callWaiting {
            callWaitingEnabled = try? await routerClient.getCallWaiting(routerAddress: addr, deviceId: deviceId)
        }
        if caps.callBlocking {
            blockedContacts = (try? await routerClient.listBlockedContacts(routerAddress: addr, deviceId: deviceId)) ?? []
        }
    }

    public func setCallWaiting(_ enabled: Bool) async {
        guard let addr = router?.address else { return }
        if let res = try? await routerClient.setCallWaiting(routerAddress: addr, deviceId: deviceId, enabled: enabled) {
            callWaitingEnabled = res
        }
    }

    public func blockNumber(_ number: String) async {
        guard let addr = router?.address else { return }
        let trimmed = number.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if (try? await routerClient.mutateBlockedContact(routerAddress: addr, deviceId: deviceId, number: trimmed, add: true)) != nil {
            blockedContacts = (try? await routerClient.listBlockedContacts(routerAddress: addr, deviceId: deviceId)) ?? blockedContacts
        }
    }

    public func unblockNumber(_ number: String) async {
        guard let addr = router?.address else { return }
        if (try? await routerClient.mutateBlockedContact(routerAddress: addr, deviceId: deviceId, number: number, add: false)) != nil {
            blockedContacts = (try? await routerClient.listBlockedContacts(routerAddress: addr, deviceId: deviceId)) ?? blockedContacts
        }
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            launchAtLogin = SMAppService.mainApp.status == .enabled
        } catch {
            notice = error.localizedDescription
        }
    }

    // MARK: - Engine Events

    private func handleEngineEvent(_ event: EngineEvent) {
        switch event {
        case .reg(let state, let code, let reason, _):
            if state == "registered" {
                lineState = .registered
                lineDetail = config?.displayNumber ?? "Connected"
            } else if state == "registering" {
                lineState = .connecting
                lineDetail = "Registering…"
            } else if state == "failed" {
                lineState = .retrying
                lineDetail = reason.isEmpty ? "Registration failed (\(code))" : reason
            }
        case .devicesChanged:
            Task { await refreshDevices() }
        case .audioError(let err):
            notice = "Audio error: \(err)"
        case .busyReject(let number, let name):
            let canonical = PhoneNumber.canonical(number)
            appendHistory(CallHistoryItem(
                kind: .missed,
                number: canonical,
                name: name.isEmpty ? (contacts.lookup(canonical) ?? "") : name,
                durationSec: 0,
                reason: "Called while busy"
            ))
        case .call(let ev):
            handleCallEvent(ev)
        default:
            break
        }
    }

    private func handleCallEvent(_ ev: CallEventPayload) {
        let canonical = PhoneNumber.canonical(ev.number)
        let displayName = ev.name.isEmpty ? (contacts.lookup(canonical) ?? "") : ev.name

        // Promoted secondary call becomes primary
        if !ev.secondary, let sec = secondaryCall, sec.engineCallId == ev.callId {
            secondaryCall = nil
            var promoted = sec
            promoted.state = ev.state
            promoted.held = ev.held
            promoted.remoteHeld = ev.remoteHeld
            call = promoted
            return
        }

        if ev.secondary || (secondaryCall?.engineCallId == ev.callId) {
            if ev.state == .ended {
                if let sec = secondaryCall {
                    recordCompleted(sec, elsewhere: ev.elsewhere)
                }
                secondaryCall = nil
            } else if var sec = secondaryCall {
                sec.state = ev.state
                sec.held = ev.held
                sec.remoteHeld = ev.remoteHeld
                if ev.state == .active && sec.answeredAt == nil { sec.answeredAt = Date() }
                secondaryCall = sec
            } else {
                secondaryCall = CallSession(
                    engineCallId: ev.callId,
                    direction: ev.direction,
                    number: canonical,
                    name: displayName,
                    state: ev.state,
                    held: ev.held,
                    remoteHeld: ev.remoteHeld,
                    codec: ev.codec,
                    waiting: ev.waiting
                )
            }
            return
        }

        if ev.state == .ended {
            incomingHUD?.dismiss()
            if let existing = call {
                recordCompleted(existing, elsewhere: ev.elsewhere)
            }
            call = nil
            return
        }

        if var current = call, current.engineCallId == nil || current.engineCallId == ev.callId {
            current.engineCallId = ev.callId
            current.state = ev.state
            current.held = ev.held
            current.remoteHeld = ev.remoteHeld
            current.muted = ev.muted
            if !ev.codec.isEmpty { current.codec = ev.codec }
            if ev.state == .active && current.answeredAt == nil {
                current.answeredAt = Date()
                incomingHUD?.dismiss()
            }
            call = current
        } else if ev.direction == .incoming {
            let incoming = CallSession(
                engineCallId: ev.callId,
                direction: .incoming,
                number: canonical,
                name: displayName,
                state: ev.state,
                held: ev.held,
                remoteHeld: ev.remoteHeld,
                codec: ev.codec
            )
            call = incoming
            if ev.state == .incoming {
                incomingHUD?.present(callerName: displayName.isEmpty ? canonical : displayName, number: canonical)
            }
        }
    }

    private func recordCompleted(_ session: CallSession, elsewhere: Bool) {
        let duration = session.answeredAt.map { max(0, Int(Date().timeIntervalSince($0))) } ?? 0
        let kind: CallHistoryItem.Kind
        if session.direction == .incoming && session.answeredAt == nil && !elsewhere {
            kind = .missed
        } else {
            kind = session.direction == .incoming ? .incoming : .outgoing
        }
        appendHistory(CallHistoryItem(
            kind: kind,
            number: session.number,
            name: session.name,
            at: session.startedAt,
            durationSec: duration,
            reason: elsewhere ? "Answered on another device" : ""
        ))
    }

    private func appendHistory(_ item: CallHistoryItem) {
        history.insert(item, at: 0)
        historyStore.save(history)
    }
}

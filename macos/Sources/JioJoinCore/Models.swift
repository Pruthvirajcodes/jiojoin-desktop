import Foundation

public struct ProvisioningConfig: Sendable, Equatable, Codable {
    public let sipServer: String
    public let sipPort: Int
    public let publicIdentity: String
    public let privateIdentity: String
    public let password: String
    public let homeDomain: String
    public let displayNumber: String
    public let realm: String
    public let instanceId: String
    public let pani: String

    public init(
        sipServer: String,
        sipPort: Int,
        publicIdentity: String,
        privateIdentity: String,
        password: String,
        homeDomain: String,
        displayNumber: String,
        realm: String,
        instanceId: String,
        pani: String
    ) {
        self.sipServer = sipServer
        self.sipPort = sipPort
        self.publicIdentity = publicIdentity
        self.privateIdentity = privateIdentity
        self.password = password
        self.homeDomain = homeDomain
        self.displayNumber = displayNumber
        self.instanceId = instanceId
        self.realm = realm
        self.pani = pani
    }
}

public enum ProvisioningReply: Sendable, Equatable {
    case config(ProvisioningConfig)
    case notAuthorised
    case otpSent(maskedPhone: String?)
    case deviceLimit
    case routerOffline
    case invalidOtp
    case unexpected(status: Int, detail: String)
}

public struct RouterCapabilities: Sendable, Equatable, Codable {
    public let callWaiting: Bool
    public let callBlocking: Bool
    public let voicemail: Bool
    public let sms: Bool
    public let selfHelpLogs: Bool
    public let autoWhitelist: Bool

    public init(
        callWaiting: Bool = false,
        callBlocking: Bool = false,
        voicemail: Bool = false,
        sms: Bool = false,
        selfHelpLogs: Bool = false,
        autoWhitelist: Bool = false
    ) {
        self.callWaiting = callWaiting
        self.callBlocking = callBlocking
        self.voicemail = voicemail
        self.sms = sms
        self.selfHelpLogs = selfHelpLogs
        self.autoWhitelist = autoWhitelist
    }
}

public struct RouterReachability: Sendable, Equatable, Codable {
    public let pcscf: String?
    public let ccs: String?

    public init(pcscf: String?, ccs: String?) {
        self.pcscf = pcscf
        self.ccs = ccs
    }
}

public struct OntDetails: Sendable, Equatable, Codable {
    public let model: String
    public let softwareVersion: String
    public let platform: String
    public let jfvVersion: String
    public let imsRegistered: Bool
    public let ipv6Available: Bool
    public let configStatus: String
    public let reachability: RouterReachability?
    public let capabilities: RouterCapabilities?

    public init(
        model: String,
        softwareVersion: String,
        platform: String,
        jfvVersion: String,
        imsRegistered: Bool,
        ipv6Available: Bool,
        configStatus: String,
        reachability: RouterReachability? = nil,
        capabilities: RouterCapabilities? = nil
    ) {
        self.model = model
        self.softwareVersion = softwareVersion
        self.platform = platform
        self.jfvVersion = jfvVersion
        self.imsRegistered = imsRegistered
        self.ipv6Available = ipv6Available
        self.configStatus = configStatus
        self.reachability = reachability
        self.capabilities = capabilities
    }
}

public enum RouterDiscoverySource: String, Sendable, Equatable, Codable {
    case override
    case bonjour
    case dns
    case gateway
    case fallback
}

public struct RouterInfo: Sendable, Equatable, Codable {
    public let address: String
    public let source: RouterDiscoverySource
    public let ont: OntDetails?

    public init(address: String, source: RouterDiscoverySource, ont: OntDetails? = nil) {
        self.address = address
        self.source = source
        self.ont = ont
    }
}

public enum AudioTransport: String, Sendable, Equatable, Codable {
    case builtin
    case bluetooth
    case usb
    case virtual
    case hdmi
    case airplay
    case aggregate
    case other
}

public struct AudioDevice: Sendable, Equatable, Identifiable, Codable {
    public var id: String { name }
    public let name: String
    public let inputs: Int
    public let outputs: Int
    public let transport: AudioTransport
    public let sampleRate: Int

    public init(
        name: String,
        inputs: Int,
        outputs: Int,
        transport: AudioTransport = .other,
        sampleRate: Int = 0
    ) {
        self.name = name
        self.inputs = inputs
        self.outputs = outputs
        self.transport = transport
        self.sampleRate = sampleRate
    }
}

public enum LineState: String, Sendable, Equatable {
    case disconnected
    case discovering
    case needsPairing
    case connecting
    case registered
    case retrying
    case error
}

public enum CallDirection: String, Sendable, Equatable, Codable {
    case incoming
    case outgoing
}

public enum CallPhase: String, Sendable, Equatable, Codable {
    case dialing
    case ringing
    case incoming
    case connecting
    case active
    case ended
}

public struct CallSession: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var engineCallId: Int?
    public let direction: CallDirection
    public let number: String
    public var name: String
    public var state: CallPhase
    public let startedAt: Date
    public var answeredAt: Date?
    public var muted: Bool
    public var held: Bool
    public var remoteHeld: Bool
    public var codec: String
    public var waiting: Bool
    public var endReason: String

    public init(
        id: UUID = UUID(),
        engineCallId: Int? = nil,
        direction: CallDirection,
        number: String,
        name: String = "",
        state: CallPhase,
        startedAt: Date = Date(),
        answeredAt: Date? = nil,
        muted: Bool = false,
        held: Bool = false,
        remoteHeld: Bool = false,
        codec: String = "",
        waiting: Bool = false,
        endReason: String = ""
    ) {
        self.id = id
        self.engineCallId = engineCallId
        self.direction = direction
        self.number = number
        self.name = name
        self.state = state
        self.startedAt = startedAt
        self.answeredAt = answeredAt
        self.muted = muted
        self.held = held
        self.remoteHeld = remoteHeld
        self.codec = codec
        self.waiting = waiting
        self.endReason = endReason
    }
}

public struct CallHistoryItem: Sendable, Equatable, Identifiable, Codable {
    public enum Kind: String, Sendable, Equatable, Codable {
        case incoming
        case outgoing
        case missed
        case failed
    }

    public let id: UUID
    public let kind: Kind
    public let number: String
    public let name: String
    public let at: Date
    public let durationSec: Int
    public let reason: String

    public init(
        id: UUID = UUID(),
        kind: Kind,
        number: String,
        name: String = "",
        at: Date = Date(),
        durationSec: Int = 0,
        reason: String = ""
    ) {
        self.id = id
        self.kind = kind
        self.number = number
        self.name = name
        self.at = at
        self.durationSec = durationSec
        self.reason = reason
    }
}

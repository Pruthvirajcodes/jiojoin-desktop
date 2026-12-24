import Foundation

public enum EngineEvent: Sendable, Equatable {
    case ready(protocolVersion: Int, engine: String)
    case fatal(error: String)
    case reg(state: String, code: Int, reason: String, expires: Int)
    case transport(state: String, reason: String)
    case call(CallEventPayload)
    case busyReject(number: String, name: String)
    case audioError(error: String)
    case devicesChanged
    case level(mic: Int, speaker: Int)
}

public struct CallEventPayload: Sendable, Equatable {
    public let callId: Int
    public let direction: CallDirection
    public let state: CallPhase
    public let number: String
    public let name: String
    public let code: Int
    public let reason: String
    public let held: Bool
    public let remoteHeld: Bool
    public let muted: Bool
    public let codec: String
    public let secondary: Bool
    public let waiting: Bool
    public let elsewhere: Bool
}

public enum EngineError: Error, LocalizedError {
    case notRunning
    case binaryNotFound
    case remote(String)
    case timeout(String)

    public var errorDescription: String? {
        switch self {
        case .notRunning: return "The calling engine is not running."
        case .binaryNotFound: return "jiojoin-engine binary was not found."
        case .remote(let msg): return msg
        case .timeout(let cmd): return "Engine did not respond to \(cmd)."
        }
    }
}

/// Detects the classic macOS AirPods / Bluetooth HFP quality drop (mic + speaker both on Bluetooth)
/// and suggests a crisp split route (Bluetooth speaker + built-in/USB microphone).
public struct AudioRouteAdvice: Sendable, Equatable {
    public let isBluetoothHfpDrop: Bool
    public let recommendedMicName: String?
    public let message: String?

    public init(
        isBluetoothHfpDrop: Bool,
        recommendedMicName: String?,
        message: String?
    ) {
        self.isBluetoothHfpDrop = isBluetoothHfpDrop
        self.recommendedMicName = recommendedMicName
        self.message = message
    }
}

public enum AudioRouteAdvisor {
    public static func evaluate(
        devices: [AudioDevice],
        selectedInputName: String?,
        selectedOutputName: String?
    ) -> AudioRouteAdvice {
        let inputs = devices.filter { $0.inputs > 0 }
        let outputs = devices.filter { $0.outputs > 0 }

        let activeInput = inputs.first(where: { $0.name == selectedInputName }) ?? inputs.first
        let activeOutput = outputs.first(where: { $0.name == selectedOutputName }) ?? outputs.first

        guard let input = activeInput, let output = activeOutput else {
            return AudioRouteAdvice(isBluetoothHfpDrop: false, recommendedMicName: nil, message: nil)
        }

        if input.transport == .bluetooth && output.transport == .bluetooth {
            let betterMic = inputs.first(where: { $0.transport == .usb })
                ?? inputs.first(where: { $0.transport == .builtin })
            let msg: String
            if let betterMic {
                msg = "Using \(input.name) mic switches Bluetooth to low-bandwidth HFP. Switch mic to \(betterMic.name) for HD playback."
            } else {
                msg = "Bluetooth mic + speaker active: macOS drops output to HFP mono during calls."
            }
            return AudioRouteAdvice(
                isBluetoothHfpDrop: true,
                recommendedMicName: betterMic?.name,
                message: msg
            )
        }

        return AudioRouteAdvice(isBluetoothHfpDrop: false, recommendedMicName: nil, message: nil)
    }
}

/// Pure, testable newline-delimited JSON protocol codec for `jiojoin-engine` v1.
public final class EngineProtocol: @unchecked Sendable {
    private let lock = NSLock()
    private var nextId = 1
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var buffer = Data()
    private var closed = false

    private let writeLine: @Sendable (String) -> Void
    private let onEvent: @Sendable (EngineEvent) -> Void

    public init(
        writeLine: @escaping @Sendable (String) -> Void,
        onEvent: @escaping @Sendable (EngineEvent) -> Void
    ) {
        self.writeLine = writeLine
        self.onEvent = onEvent
    }

    public func receive(_ chunk: String) {
        receive(Data(chunk.utf8))
    }

    public func receive(_ chunk: Data) {
        var lines: [String] = []
        lock.lock()
        buffer.append(chunk)
        while let end = buffer.firstIndex(of: 10) {
            let line = String(decoding: buffer[..<end], as: UTF8.self)
            buffer.removeSubrange(...end)
            if !line.isEmpty { lines.append(line) }
        }
        lock.unlock()

        for line in lines {
            handleLine(line)
        }
    }

    public func request(_ cmd: String, params: [String: Any] = [:]) async throws -> [String: Any] {
        var payload = params
        let id: Int = try lock.withLock {
            if closed { throw EngineError.notRunning }
            let current = nextId
            nextId += 1
            return current
        }

        payload["id"] = id
        payload["cmd"] = cmd
        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [])
        guard let line = String(data: jsonData, encoding: .utf8) else {
            throw EngineError.remote("Could not encode command \(cmd)")
        }

        return try await withCheckedThrowingContinuation { continuation in
            let isClosed = lock.withLock { () -> Bool in
                if closed { return true }
                pending[id] = continuation
                return false
            }
            if isClosed {
                continuation.resume(throwing: EngineError.notRunning)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self else { return }
                let pending = self.lock.withLock { self.pending.removeValue(forKey: id) }
                pending?.resume(throwing: EngineError.timeout(cmd))
            }
            writeLine(line + "\n")
        }
    }

    public func close(reason: String = "Engine stopped") {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        let waiting = pending
        pending.removeAll()
        lock.unlock()

        for (_, cont) in waiting {
            cont.resume(throwing: EngineError.remote(reason))
        }
    }

    private func handleLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return }

        if let ev = dict["event"] as? String {
            if let parsed = Self.parseEvent(name: ev, dict: dict) {
                onEvent(parsed)
            }
            return
        }

        guard let id = dict["id"] as? Int else { return }
        lock.lock()
        let cont = pending.removeValue(forKey: id)
        lock.unlock()

        guard let cont else { return }
        if dict["ok"] as? Bool == true {
            cont.resume(returning: dict)
        } else {
            let msg = dict["error"] as? String ?? "Engine error"
            cont.resume(throwing: EngineError.remote(msg))
        }
    }

    public static func parseEvent(name: String, dict: [String: Any]) -> EngineEvent? {
        switch name {
        case "ready":
            return .ready(
                protocolVersion: dict["protocol"] as? Int ?? 1,
                engine: dict["engine"] as? String ?? ""
            )
        case "fatal":
            return .fatal(error: dict["error"] as? String ?? "Fatal engine error")
        case "reg":
            return .reg(
                state: dict["state"] as? String ?? "failed",
                code: dict["code"] as? Int ?? 0,
                reason: dict["reason"] as? String ?? "",
                expires: dict["expires"] as? Int ?? 0
            )
        case "transport":
            return .transport(
                state: dict["state"] as? String ?? "disconnected",
                reason: dict["reason"] as? String ?? ""
            )
        case "call":
            let rawState = dict["state"] as? String ?? "ended"
            let phase: CallPhase
            switch rawState {
            case "calling": phase = .dialing
            case "ringing": phase = .ringing
            case "incoming": phase = .incoming
            case "connecting": phase = .connecting
            case "active": phase = .active
            default: phase = .ended
            }
            let dir: CallDirection = (dict["direction"] as? String == "out") ? .outgoing : .incoming
            return .call(CallEventPayload(
                callId: dict["callId"] as? Int ?? 0,
                direction: dir,
                state: phase,
                number: dict["number"] as? String ?? "",
                name: dict["name"] as? String ?? "",
                code: dict["code"] as? Int ?? 0,
                reason: dict["reason"] as? String ?? "",
                held: dict["held"] as? Bool ?? false,
                remoteHeld: dict["remoteHeld"] as? Bool ?? false,
                muted: dict["muted"] as? Bool ?? false,
                codec: dict["codec"] as? String ?? "",
                secondary: dict["secondary"] as? Bool ?? false,
                waiting: dict["waiting"] as? Bool ?? false,
                elsewhere: dict["elsewhere"] as? Bool ?? false
            ))
        case "busyReject":
            return .busyReject(
                number: dict["number"] as? String ?? "",
                name: dict["name"] as? String ?? ""
            )
        case "audioError":
            return .audioError(error: dict["error"] as? String ?? "Audio error")
        case "devicesChanged":
            return .devicesChanged
        case "level":
            return .level(
                mic: dict["mic"] as? Int ?? 0,
                speaker: dict["speaker"] as? Int ?? 0
            )
        default:
            return nil
        }
    }

    public static func parseDevices(from reply: [String: Any]) -> [AudioDevice] {
        guard let list = reply["devices"] as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            guard let name = item["name"] as? String, !name.isEmpty else { return nil }
            let rawTransport = (item["transport"] as? String ?? "other").lowercased()
            let transport = AudioTransport(rawValue: rawTransport) ?? .other
            return AudioDevice(
                name: name,
                inputs: item["inputs"] as? Int ?? 0,
                outputs: item["outputs"] as? Int ?? 0,
                transport: transport,
                sampleRate: item["sampleRate"] as? Int ?? 0
            )
        }
    }
}

/// Manages spawning and cleanly shutting down the native `jiojoin-engine` C sidecar.
public final class EngineProcessManager: @unchecked Sendable {
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var proto: EngineProtocol?
    private let onEvent: @Sendable (EngineEvent) -> Void
    private let onExit: @Sendable (Int32) -> Void

    public init(
        onEvent: @escaping @Sendable (EngineEvent) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) {
        self.onEvent = onEvent
        self.onExit = onExit
    }

    public static func locateEngineBinary() -> URL? {
        if let envPath = ProcessInfo.processInfo.environment["JIOJOIN_ENGINE_PATH"],
           FileManager.default.isExecutableFile(atPath: envPath) {
            return URL(fileURLWithPath: envPath)
        }
        if let res = Bundle.main.resourceURL?.appendingPathComponent("engine/jiojoin-engine"),
           FileManager.default.isExecutableFile(atPath: res.path) {
            return res
        }
        let cwd = FileManager.default.currentDirectoryPath
        let candidates = [
            "\(cwd)/engine/dist/darwin-arm64/jiojoin-engine",
            "\(cwd)/../engine/dist/darwin-arm64/jiojoin-engine",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    public func start(binaryURL: URL? = nil) async throws {
        stop()
        guard let url = binaryURL ?? Self.locateEngineBinary() else {
            throw EngineError.binaryNotFound
        }

        let proc = Process()
        proc.executableURL = url
        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        let protocolCodec = EngineProtocol(
            writeLine: { line in
                if let data = line.data(using: .utf8) {
                    try? inPipe.fileHandleForWriting.write(contentsOf: data)
                }
            },
            onEvent: onEvent
        )

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            protocolCodec.receive(data)
        }

        let exitCallback = onExit
        proc.terminationHandler = { p in
            protocolCodec.close(reason: "Engine exited (\(p.terminationStatus))")
            exitCallback(p.terminationStatus)
        }

        try proc.run()
        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        self.proto = protocolCodec

        _ = try await protocolCodec.request("hello")
    }

    public func request(_ cmd: String, params: [String: Any] = [:]) async throws -> [String: Any] {
        guard let proto else { throw EngineError.notRunning }
        return try await proto.request(cmd, params: params)
    }

    public func stop() {
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        proto?.close(reason: "Stopped by app")
        if let proc = process, proc.isRunning {
            proc.terminate()
        }
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        proto = nil
    }
}

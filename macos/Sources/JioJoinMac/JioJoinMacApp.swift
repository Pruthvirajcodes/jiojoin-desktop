import JioJoinCore
import SwiftUI

@main
struct JioJoinMacApp: App {
    @StateObject private var store = JioJoinStore()

    var body: some Scene {
        WindowGroup("JioJoin") {
            RootView(store: store)
                .frame(minWidth: 680, minHeight: 460)
                .task { store.bootstrap() }
        }
        .defaultSize(width: 780, height: 540)

        MenuBarExtra {
            MenuBarContent(store: store)
        } label: {
            Label("JioJoin", systemImage: menuBarIcon)
        }
    }

    private var menuBarIcon: String {
        if store.call != nil { return "phone.connection.fill" }
        switch store.lineState {
        case .registered: return "phone.fill"
        case .connecting, .discovering: return "phone.arrow.up.right"
        default: return "phone.slash"
        }
    }
}

private enum NavSection: String, CaseIterable, Identifiable {
    case keypad = "Keypad"
    case recents = "Recents"
    case settings = "Settings"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .keypad: return "circle.grid.3x3"
        case .recents: return "clock"
        case .settings: return "gear"
        }
    }
}

private struct RootView: View {
    @ObservedObject var store: JioJoinStore
    @State private var selection: NavSection? = .keypad

    var body: some View {
        NavigationSplitView {
            List(NavSection.allCases, selection: $selection) { item in
                Label(item.rawValue, systemImage: item.icon)
                    .tag(item)
            }
            .listStyle(.sidebar)
            .safeAreaInset(edge: .bottom) {
                LineStatusFooter(store: store)
            }
        } detail: {
            if let call = store.call {
                ActiveCallView(store: store, call: call)
            } else if store.lineState == .needsPairing {
                PairingView(store: store)
            } else {
                switch selection ?? .keypad {
                case .keypad: KeypadView(store: store)
                case .recents: RecentsView(store: store)
                case .settings: SettingsView(store: store)
                }
            }
        }
    }
}

private struct LineStatusFooter: View {
    @ObservedObject var store: JioJoinStore

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(store.config?.displayNumber ?? store.lineState.rawValue.capitalized)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                if !store.lineDetail.isEmpty {
                    Text(store.lineDetail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var dotColor: Color {
        switch store.lineState {
        case .registered: return .green
        case .connecting, .discovering, .retrying: return .orange
        default: return .red
        }
    }
}

private struct KeypadView: View {
    @ObservedObject var store: JioJoinStore
    @State private var digits = ""

    private let rows = [
        ["1", "2", "3"],
        ["4", "5", "6"],
        ["7", "8", "9"],
        ["*", "0", "#"],
    ]

    var body: some View {
        VStack(spacing: 20) {
            TextField("Enter number", text: $digits)
                .textFieldStyle(.plain)
                .font(.system(size: 28, weight: .light, design: .rounded))
                .multilineTextAlignment(.center)
                .onSubmit {
                    Task { await store.dial(digits) }
                }
                .padding(.horizontal, 32)

            VStack(spacing: 12) {
                ForEach(rows, id: \.self) { row in
                    HStack(spacing: 16) {
                        ForEach(row, id: \.self) { key in
                            Button {
                                digits.append(key)
                            } label: {
                                Text(key)
                                    .font(.title2.weight(.regular))
                                    .frame(width: 58, height: 58)
                            }
                            .buttonStyle(.bordered)
                            .clipShape(Circle())
                        }
                    }
                }
            }

            HStack(spacing: 16) {
                Button {
                    Task { await store.dial(digits) }
                } label: {
                    Label("Call", systemImage: "phone.fill")
                        .frame(minWidth: 120)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.large)
                .disabled(digits.trimmingCharacters(in: .whitespaces).isEmpty || store.lineState != .registered)

                if !digits.isEmpty {
                    Button {
                        digits.removeLast()
                    } label: {
                        Image(systemName: "delete.left")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            }

            if !store.notice.isEmpty {
                Text(store.notice)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(32)
    }
}

private struct ActiveCallView: View {
    @ObservedObject var store: JioJoinStore
    let call: CallSession

    var body: some View {
        VStack(spacing: 20) {
            if let sec = store.secondaryCall {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(sec.name.isEmpty ? sec.number : sec.name)
                            .font(.subheadline.weight(.medium))
                        Text(sec.state == .incoming ? "Incoming call waiting" : "On hold")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if sec.state == .incoming {
                        Button("Hold & Answer") { Task { await store.answerSecondary() } }
                            .buttonStyle(.borderedProminent)
                            .tint(.green)
                        Button("Decline") { Task { await store.declineSecondary() } }
                            .buttonStyle(.bordered)
                    } else {
                        Button("Swap") { Task { await store.swapCalls() } }
                            .buttonStyle(.bordered)
                        Button("End") { Task { await store.declineSecondary() } }
                            .buttonStyle(.bordered)
                    }
                }
                .padding(12)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
                .frame(maxWidth: 420)
            }

            Spacer()
            VStack(spacing: 6) {
                Text(call.name.isEmpty ? call.number : call.name)
                    .font(.title.weight(.semibold))
                if !call.name.isEmpty {
                    Text(call.number).foregroundStyle(.secondary)
                }
                Text(call.held ? "On Hold" : call.state.rawValue.capitalized)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if !call.codec.isEmpty {
                    Text(call.codec)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            HStack(spacing: 14) {
                if call.state == .incoming {
                    Button { Task { await store.answer() } } label: {
                        Label("Answer", systemImage: "phone.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.large)
                } else {
                    Button { Task { await store.toggleMute() } } label: {
                        Label(call.muted ? "Unmute" : "Mute", systemImage: call.muted ? "mic.slash.fill" : "mic.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Button { Task { await store.toggleHold() } } label: {
                        Label(call.held ? "Resume" : "Hold", systemImage: call.held ? "play.fill" : "pause.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }

                Button(role: .destructive) { Task { await store.hangup() } } label: {
                    Label(call.state == .incoming ? "Decline" : "End", systemImage: "phone.down.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.large)
            }
            Spacer()
        }
        .padding(32)
    }
}

private struct RecentsView: View {
    @ObservedObject var store: JioJoinStore

    var body: some View {
        List(store.history) { item in
            HStack {
                Image(systemName: icon(for: item.kind))
                    .foregroundStyle(item.kind == .missed ? .red : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name.isEmpty ? item.number : item.name)
                        .font(.body)
                    Text(item.at.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if item.durationSec > 0 {
                    Text("\(item.durationSec)s")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Button {
                    Task { await store.dial(item.number) }
                } label: {
                    Image(systemName: "phone")
                }
                .buttonStyle(.borderless)
            }
        }
        .overlay {
            if store.history.isEmpty {
                Text("No recent calls")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func icon(for kind: CallHistoryItem.Kind) -> String {
        switch kind {
        case .incoming: return "phone.arrow.down.left"
        case .outgoing: return "phone.arrow.up.right"
        case .missed: return "phone.arrow.down.left"
        case .failed: return "exclamationmark.circle"
        }
    }
}

private struct PairingView: View {
    @ObservedObject var store: JioJoinStore
    @State private var otp = ""

    var body: some View {
        VStack(spacing: 16) {
            Text("Pair with JioFiber")
                .font(.title2.weight(.semibold))
            Text("Your router requires a one-time OTP sent to your registered Jio number.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)

            if store.otpRequested {
                if let masked = store.otpMaskedPhone {
                    Text("OTP sent to \(masked)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                TextField("6-digit OTP", text: $otp)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 180)
                Button("Verify OTP") {
                    Task { await store.submitOTP(otp) }
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button("Send OTP") {
                    Task { await store.requestOTP() }
                }
                .buttonStyle(.borderedProminent)
            }

            if !store.otpError.isEmpty {
                Text(store.otpError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(32)
    }
}

private struct SettingsView: View {
    @ObservedObject var store: JioJoinStore
    @State private var blockDraft = ""

    var body: some View {
        Form {
            Section("Line") {
                LabeledContent("Number", value: store.config?.displayNumber ?? "—")
                LabeledContent("Router", value: store.router.map { "\($0.address) (\($0.source.rawValue))" } ?? "Not found")
                if let ont = store.router?.ont, !ont.model.isEmpty {
                    LabeledContent("ONT", value: "\(ont.model) · \(ont.softwareVersion)")
                }
                if store.router?.ont?.capabilities?.callWaiting == true {
                    Toggle("Call waiting", isOn: Binding(
                        get: { store.callWaitingEnabled == true },
                        set: { next in Task { await store.setCallWaiting(next) } }
                    ))
                }
                HStack {
                    Button("Reconnect") { Task { await store.connect() } }
                    Button("Sign out & release router slot", role: .destructive) {
                        Task { await store.signOut(releaseRouterSlot: true) }
                    }
                }
            }

            if store.router?.ont?.capabilities?.callBlocking == true {
                Section("Blocked numbers") {
                    HStack {
                        TextField("Number to block", text: $blockDraft)
                        Button("Block") {
                            let target = blockDraft
                            blockDraft = ""
                            Task { await store.blockNumber(target) }
                        }
                    }
                    ForEach(store.blockedContacts, id: \.self) { num in
                        HStack {
                            Text(num)
                            Spacer()
                            Button("Unblock") { Task { await store.unblockNumber(num) } }
                                .buttonStyle(.borderless)
                        }
                    }
                }
            }

            Section("Audio") {
                Picker("Microphone", selection: Binding(
                    get: { store.selectedInputName },
                    set: { name in Task { await store.selectAudioDevices(inputName: name, outputName: store.selectedOutputName) } }
                )) {
                    Text("System default").tag("")
                    ForEach(store.devices.filter { $0.inputs > 0 }) { dev in
                        Text("\(dev.name) (\(dev.transport.rawValue))").tag(dev.name)
                    }
                }
                Picker("Speaker", selection: Binding(
                    get: { store.selectedOutputName },
                    set: { name in Task { await store.selectAudioDevices(inputName: store.selectedInputName, outputName: name) } }
                )) {
                    Text("System default").tag("")
                    ForEach(store.devices.filter { $0.outputs > 0 }) { dev in
                        Text("\(dev.name) (\(dev.transport.rawValue))").tag(dev.name)
                    }
                }
                if store.routeAdvice.isBluetoothHfpDrop, let msg = store.routeAdvice.message {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(.orange)
                        if let recName = store.routeAdvice.recommendedMicName {
                            Button("Use \(recName) mic (Keep AirPods HD)") {
                                Task { await store.applySplitAirPodsRoute() }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
            }

            Section("General") {
                Toggle("Launch at login", isOn: Binding(
                    get: { store.launchAtLogin },
                    set: { store.setLaunchAtLogin($0) }
                ))
                TextField("Router IP override (optional)", text: $store.routerOverride)
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

private struct MenuBarContent: View {
    @ObservedObject var store: JioJoinStore

    var body: some View {
        Text(store.config?.displayNumber ?? "JioJoin")
            .font(.headline)
        Text(store.lineDetail.isEmpty ? store.lineState.rawValue.capitalized : store.lineDetail)
            .font(.caption)
        Divider()
        if let call = store.call {
            Text("On call: \(call.name.isEmpty ? call.number : call.name)")
            Button(call.muted ? "Unmute" : "Mute") { Task { await store.toggleMute() } }
            Button("End call") { Task { await store.hangup() } }
            Divider()
        }
        Button("Reconnect") { Task { await store.connect() } }
        Button("Quit") { NSApplication.shared.terminate(nil) }
    }
}
